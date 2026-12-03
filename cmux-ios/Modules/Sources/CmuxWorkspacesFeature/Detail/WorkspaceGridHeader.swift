import CmuxDesignSystem
import CmuxDomain
import CmuxTabsKit
import SwiftUI
import UIKit

/// The tab grid's top row: back to the workspace list, and which workspace this is (the tabs
/// library draws More on the trailing side at the same height). Its own view, so the tab count it
/// reads re-runs only this row when the tabs change.
struct WorkspaceGridHeader: View {
    let name: String
    let macName: String
    let tabs: any WorkspaceTabs
    let back: @MainActor () -> Void
    /// The tabs library's top-control metrics, so Back matches More and the bottom bar.
    private let metrics = TabsKitTheme.workspace.metrics

    var body: some View {
        ZStack {
            VStack(spacing: 1) {
                Text(name)
                    .font(Typeface.screenTitle)
                    .foregroundStyle(Palette.label)
                    .accessibilityIdentifier("workspace.grid.title")
                Text(macLine)
                    .font(Typeface.meta)
                    .foregroundStyle(Palette.label2)
            }
            .lineLimit(1)
            .frame(maxWidth: 220)
            HStack {
                Button(action: back) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: metrics.toolbarGlyph, weight: .medium))
                        .foregroundStyle(Palette.label)
                        .frame(width: metrics.overviewTopControl, height: metrics.overviewTopControl)
                        .contentShape(.circle)
                }
                .buttonStyle(GlassPressStyle())
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Workspaces")
                .accessibilityIdentifier("workspace.grid.back")
                Spacer()
            }
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.top, Spacing.xs)
    }

    private var macLine: String {
        let count = tabs.tabs.count
        return "\(macName) · \(count == 1 ? "1 tab" : "\(count) tabs")"
    }
}

/// For a label on interactive Liquid Glass: the glass's own press is the pressed look, so the
/// label never dims or changes while it is held.
struct GlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// SwiftUI turns the navigation controller's back swipes off while the navigation bar is hidden. A
/// workspace hides the bar (the tabs chrome draws its own, with its own Back) but must still swipe
/// back like any pushed screen: this turns the edge swipe and the full-width swipe back on, every
/// time SwiftUI could have reset them (appear and layout), with a delegate that allows them only
/// when there is something to go back to.
struct InteractivePopEnabler: UIViewControllerRepresentable {
    /// Whether a drag that starts at a point of the window belongs to the tab's content, so
    /// neither swipe starts there (`TabContentProvider.excludesSwipeBack(at:in:)`).
    var excludes: @MainActor (CGPoint, UIWindow?) -> Bool = { _, _ in false }

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.excludes = excludes
        controller.enable()
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        var excludes: @MainActor (CGPoint, UIWindow?) -> Bool = { _, _ in false }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            enable()
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            enable()
        }

        func enable() {
            guard let navigation = navigationController else { return }
            if let pop = navigation.interactivePopGestureRecognizer {
                pop.isEnabled = true
                pop.delegate = self
            }
            if let content = navigation.interactiveContentPopGestureRecognizer {
                content.isEnabled = true
                content.delegate = self
            }
        }

        func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
            guard (navigationController?.viewControllers.count ?? 0) > 1 else { return false }
            let start = Self.startPoint(of: recognizer, in: view.window)
            // Not from where the tab's content says a drag is its own (a terminal's key bar, which
            // reaches both screen edges): neither swipe.
            if excludes(start, view.window) { return false }
            // This delegate replaces UIKit's own for the full-width swipe, so it also keeps that
            // swipe off views with their own sideways drag. The edge swipe starts at the screen
            // edge, where none of these live.
            if recognizer === navigationController?.interactiveContentPopGestureRecognizer,
               Self.startsOnOwnDrag(start, in: view.window) {
                return false
            }
            return true
        }

        /// Whether a swipe that started at `point` began on a view with its own sideways drag: text
        /// being edited (a caret drag, a long draft), a scroll view wider than its bounds (code, a
        /// wide terminal), or a web page (its own history swipe).
        static func startsOnOwnDrag(_ point: CGPoint, in window: UIWindow?) -> Bool {
            guard let window, let hit = window.hitTest(point, with: nil) else { return false }
            var view: UIView? = hit
            while let current = view, current !== window {
                if current is UITextView || current is UITextField, current.isFirstResponder { return true }
                if let scroll = current as? UIScrollView, scroll.isScrollEnabled,
                   scroll.contentSize.width > scroll.bounds.width + 1 {
                    return true
                }
                if NSStringFromClass(type(of: current)).hasPrefix("WK") { return true }
                view = current.superview
            }
            return false
        }

        /// Where a pan started: UIKit asks once the finger has already moved past the slop.
        static func startPoint(of recognizer: UIGestureRecognizer, in window: UIWindow?) -> CGPoint {
            let now = recognizer.location(in: window)
            guard let pan = recognizer as? UIPanGestureRecognizer else { return now }
            let moved = pan.translation(in: window)
            return CGPoint(x: now.x - moved.x, y: now.y - moved.y)
        }
    }
}
