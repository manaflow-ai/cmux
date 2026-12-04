#if os(iOS)
import CmuxMobileDesign
import CmuxTabsKit
import OSLog
import SwiftUI
import UIKit

private let theme = CmuxMobileTheme.standard
private let morphLog = Logger(subsystem: "dev.cmux.mobile", category: "nav-morph")

/// The bar morph between the Workspaces list and a workspace (`WorkspaceNavMorphMath`): what
/// the overlay draws and the TabsKit bar hides while a push or pop is on screen. One per
/// Workspaces stack; a workspace opened anywhere else has none and pushes as before.
@MainActor
@Observable
public final class WorkspaceNavMorph {
    /// A push or a pop between the list and a workspace is on screen.
    public private(set) var running = false
    /// 0: the list's bar; 1: the workspace's. Follows the page, frame by frame.
    public internal(set) var progress: CGFloat = 0
    /// Where the open workspace's Back and Tabs rest (TabsKit's), and their appearance.
    var sides: TabsKitBarSides?
    /// The list's bar buttons on screen where they rest: Teams, and Filter with New Workspace.
    var listLeading: CGRect?
    var listTrailing: CGRect?

    public init() {}

    func begin(progress: CGFloat) {
        self.progress = progress
        running = true
    }

    func end(progress: CGFloat) {
        self.progress = progress
        running = false
    }
}

extension EnvironmentValues {
    /// The Workspaces stack's bar morph; nil where a workspace is pushed on another stack.
    @Entry public var workspaceNavMorph: WorkspaceNavMorph? = nil
}

/// Draws the morph over the Workspaces stack, where the push does not move it.
public struct WorkspaceNavMorphOverlay: View {
    let morph: WorkspaceNavMorph
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(morph: WorkspaceNavMorph) {
        self.morph = morph
    }

    public var body: some View {
        if morph.running, let sides = morph.sides {
            GeometryReader { proxy in
                let origin = proxy.frame(in: .global).origin
                ZStack(alignment: .topLeading) {
                    if let back = sides.back {
                        circle(symbol: TabsKitBarSides.backSymbol, font: TabsKitBarSides.backGlyph,
                               math: WorkspaceNavMorphMath(from: morph.listLeading, to: back, reduceMotion: reduceMotion), origin: origin)
                    }
                    if let tabs = sides.tabs {
                        circle(symbol: TabsKitBarSides.tabsSymbol, font: TabsKitBarSides.tabsGlyph,
                               math: WorkspaceNavMorphMath(from: morph.listTrailing, to: tabs, reduceMotion: reduceMotion), origin: origin)
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
            }
            .ignoresSafeArea()
            .environment(\.colorScheme, sides.dark ? .dark : .light)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            // Frame by frame from the page's position: no animation of its own.
            .transaction { $0.animation = nil }
        }
    }

    /// One glass shape: from the list button's frame to the workspace circle's, the glyph
    /// clearing from a blur. A capsule whose width meets its height is the circle.
    private func circle(symbol: String, font: Font, math: WorkspaceNavMorphMath, origin: CGPoint) -> some View {
        let shape = math.shape(at: morph.progress)
        return Image(systemName: symbol)
            .font(font)
            .foregroundStyle(theme.colors.label.color)
            .blur(radius: shape.blur)
            .opacity(shape.glyph)
            .frame(width: shape.frame.width, height: shape.frame.height)
            .glassEffect(.regular.interactive(), in: .capsule)
            .opacity(shape.glass)
            .position(x: shape.frame.midX - origin.x, y: shape.frame.midY - origin.y)
    }
}

/// The workspace screen's part: it publishes where its Back and Tabs rest, hides them while
/// the overlay draws them, and follows the push and pop. Nothing without a morph.
struct WorkspaceNavMorphHost: ViewModifier {
    @Environment(\.workspaceNavMorph) private var morph

    func body(content: Content) -> some View {
        if let morph {
            content
                .environment(\.tabsKitHidesBarSides, morph.running && morph.sides != nil)
                .onTabsKitBarSidesChange { morph.sides = $0 }
                .background(WorkspaceNavMorphDriver(morph: morph))
        } else {
            content
        }
    }
}

/// Finds the push or pop between the list and this workspace and follows it: put it in the
/// workspace screen. The page's own Back and Tabs hide while the overlay draws them.
struct WorkspaceNavMorphDriver: UIViewControllerRepresentable {
    let morph: WorkspaceNavMorph

    func makeUIViewController(context: Context) -> Controller {
        let controller = Controller()
        controller.morph = morph
        return controller
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.morph = morph
    }

    final class Controller: UIViewController {
        weak var morph: WorkspaceNavMorph?
        private var link: CADisplayLink?
        private weak var page: UIView?
        private weak var stack: UIView?

        override func loadView() {
            view = UIView()
            view.isUserInteractionEnabled = false
            view.isAccessibilityElement = false
        }

        override func viewWillAppear(_ animated: Bool) {
            super.viewWillAppear(animated)
            follow(push: true)
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            follow(push: false)
        }

        // Whatever happened, the workspace's own bar is back once it is settled or gone.
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            finish(progress: 1)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            finish(progress: 0)
        }

        /// A push from the list's root or a pop back to it, animated: follow it.
        private func follow(push: Bool) {
            guard let morph, let navigation = navigationController, let coordinator = navigation.transitionCoordinator,
                  coordinator.isAnimated, let root = navigation.viewControllers.first,
                  coordinator.viewController(forKey: push ? .from : .to) === root,
                  let workspace = coordinator.viewController(forKey: push ? .to : .from),
                  let page = coordinator.view(forKey: push ? .to : .from) ?? workspace.view else { return }
            if push { Self.readListBar(root.navigationItem, bar: navigation.navigationBar, into: morph) }
            self.page = page
            stack = navigation.view
            morph.begin(progress: push ? 0 : 1)
            morphLog.info("\(push ? "push" : "pop", privacy: .public) begins, interactive \(coordinator.isInteractive), list bar \(String(describing: morph.listLeading), privacy: .public) \(String(describing: morph.listTrailing), privacy: .public), sides \(String(describing: morph.sides), privacy: .public)")
            link?.invalidate()
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
            coordinator.animate(alongsideTransition: nil) { [weak self, weak morph] context in
                let cancelled = context.isCancelled
                MainActor.assumeIsolated {
                    let shown = push != cancelled
                    morphLog.info("\(push ? "push" : "pop", privacy: .public) ends, cancelled \(cancelled)")
                    self?.finish(progress: shown ? 1 : 0)
                    // The workspace is gone: the next one publishes its own sides.
                    if !shown { morph?.sides = nil }
                }
            }
        }

        @objc private func tick() {
            guard let morph, morph.running, let page, let stack else { return finish(progress: morph?.progress ?? 1) }
            // Before the transition's animation is committed the page's frame is already its
            // end: wait for it to move.
            guard Self.isAnimating(page, below: stack) else { return }
            let minX = Self.presentedMinX(of: page, in: stack)
            morph.progress = WorkspaceNavMorphMath.progress(pageMinX: minX, width: stack.bounds.width)
        }

        private func finish(progress: CGFloat) {
            link?.invalidate()
            link = nil
            guard let morph, morph.running else { return }
            morph.end(progress: progress)
        }

        /// The page's leading edge in `stack`, read from what is on screen (presentation layers):
        /// a push or pop moves the page or a container around it.
        static func presentedMinX(of view: UIView, in stack: UIView) -> CGFloat {
            var x: CGFloat = 0
            var current: UIView? = view
            while let v = current, v !== stack {
                let layer = v.layer.presentation() ?? v.layer
                x += layer.frame.minX
                if let parent = v.superview {
                    x -= (parent.layer.presentation() ?? parent.layer).bounds.minX
                }
                current = v.superview
            }
            return x
        }

        static func isAnimating(_ view: UIView, below stack: UIView) -> Bool {
            var current: UIView? = view
            while let v = current, v !== stack {
                if !(v.layer.animationKeys() ?? []).isEmpty { return true }
                current = v.superview
            }
            return false
        }

        /// The list's Teams button and its trailing group (Filter or View Options, and New
        /// Workspace) on screen, read while they rest, before the push moves them: from the list's
        /// bar items (`UIBarButtonItem.frame(in:)`), else from the bar's views by their labels.
        static func readListBar(_ item: UINavigationItem, bar: UINavigationBar, into morph: WorkspaceNavMorph) {
            guard let window = bar.window else { return }
            func union(_ items: [UIBarButtonItem]) -> CGRect? {
                var all: CGRect?
                for item in items {
                    guard let frame = item.frame(in: window), frame.width >= 20, frame.height >= 20 else { continue }
                    all = all.map { $0.union(frame) } ?? frame
                }
                return all
            }
            let leadingItems = (item.leftBarButtonItems ?? []) + item.leadingItemGroups.flatMap(\.barButtonItems)
            let trailingItems = (item.rightBarButtonItems ?? []) + item.trailingItemGroups.flatMap(\.barButtonItems)
            var leading = union(leadingItems)
            var trailing = union(trailingItems)
            if leading == nil || trailing == nil {
                func visit(_ view: UIView) {
                    guard !view.isHidden, view.alpha > 0.01 else { return }
                    let frame = view.convert(view.bounds, to: nil)
                    if view.accessibilityLabel == "Teams", frame.width >= 30, leading == nil {
                        leading = frame
                        return
                    }
                    if let id = view.accessibilityIdentifier,
                       ["workspaces.filter", "workspaces.viewOptions", "workspaces.new"].contains(id), frame.width >= 30 {
                        trailing = trailing.map { $0.union(frame) } ?? frame
                        return
                    }
                    view.subviews.forEach(visit)
                }
                visit(bar)
            }
            // The bar's items reach under the status bar or off screen only in a layout we don't
            // know: grow the circle in place then.
            let screen = window.bounds
            morph.listLeading = leading.flatMap { screen.contains($0) ? $0 : nil }
            morph.listTrailing = trailing.flatMap { screen.contains($0) ? $0 : nil }
            morphLog.info("list bar items: leading \(leadingItems.count) \(String(describing: leading), privacy: .public), trailing \(trailingItems.count) \(String(describing: trailing), privacy: .public)")
            #if DEBUG
            if leading == nil || trailing == nil { morphLog.info("list bar: \(Self.dump(bar), privacy: .public)") }
            #endif
        }

        #if DEBUG
        static func dump(_ view: UIView, depth: Int = 0) -> String {
            guard depth < 14 else { return "" }
            let frame = view.convert(view.bounds, to: nil)
            var line = String(repeating: " ", count: depth) + "\(type(of: view)) \(Int(frame.minX)),\(Int(frame.minY)) \(Int(frame.width))x\(Int(frame.height))"
            if let label = view.accessibilityLabel { line += " label=\(label)" }
            if let id = view.accessibilityIdentifier { line += " id=\(id)" }
            if view.alpha < 1 { line += " alpha=\(view.alpha)" }
            return ([line] + view.subviews.map { dump($0, depth: depth + 1) }).joined(separator: "\n")
        }
        #endif
    }
}
#endif
