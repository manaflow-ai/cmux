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
    /// The overlay draws: a push or a pop between the list and a workspace is on screen, or one
    /// just ended on the workspace and its own circles are not drawn yet (`handingOff`).
    public private(set) var running = false
    /// The transition ended on the workspace: TabsKit draws its circles again, and the overlay
    /// stays on top until they are (`TabsKitBarSides.shown`), so they are never gone between.
    public private(set) var handingOff = false
    /// 0: the list's bar; 1: the workspace's. Follows the transition, frame by frame.
    public internal(set) var progress: CGFloat = 0
    /// Where the open workspace's Back and Tabs rest (TabsKit's), and their appearance.
    var sides: TabsKitBarSides?
    /// The list's bar buttons on screen where they rest: Teams, and Filter with New Workspace.
    var listLeading: CGRect?
    var listTrailing: CGRect?

    public init() {}

    /// TabsKit leaves Back and Tabs to the overlay.
    var hidesKitSides: Bool { running && !handingOff && sides != nil }

    func begin(progress: CGFloat) {
        self.progress = progress
        handingOff = false
        running = true
    }

    func handOff() {
        progress = 1
        handingOff = true
    }

    func end() {
        running = false
        handingOff = false
    }

    /// The workspace's circles as TabsKit reports them: the hand-off ends once it draws them.
    func update(sides: TabsKitBarSides?) {
        self.sides = sides
        if handingOff, sides?.shown != false { end() }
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
                .environment(\.tabsKitHidesBarSides, morph.hidesKitSides)
                .onTabsKitBarSidesChange { morph.update(sides: $0) }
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
        /// A 1 pt view in the transition's container, moved from 0 to `span` (a pop: back)
        /// alongside the transition: it runs on the transition's own timing, follows the
        /// finger in an interactive pop and rolls back with a cancelled one, so its position on
        /// screen is the transition's progress.
        private var probe: UIView?
        private static let span: CGFloat = 1000
        /// The stack's bar while the list's title and buttons fade under the morph.
        private weak var bar: UINavigationBar?
        private var barFaded = false
        private var reduceMotion = false
        private var settledAt: CFTimeInterval = 0
        /// Frames the progress was read on, and the frames it could not be (no animation yet).
        private var reads = 0
        private var misses = 0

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
            settle(onWorkspace: true)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            settle(onWorkspace: false)
            if morph?.running != true { restoreBar() }
        }

        /// A push from the list's root or a pop back to it, animated: follow it.
        private func follow(push: Bool) {
            guard let morph, let navigation = navigationController, let coordinator = navigation.transitionCoordinator,
                  coordinator.isAnimated, let root = navigation.viewControllers.first,
                  coordinator.viewController(forKey: push ? .from : .to) === root else { return }
            if push { Self.readListBar(root.navigationItem, bar: navigation.navigationBar, into: morph) }
            reduceMotion = UIAccessibility.isReduceMotionEnabled
            let start: CGFloat = push ? 0 : 1
            morph.begin(progress: start)
            reads = 0
            misses = 0
            bar = navigation.navigationBar
            fadeBar(progress: start)
            probe?.removeFromSuperview()
            let probe = UIView(frame: CGRect(x: start * Self.span, y: 0, width: 1, height: 1))
            probe.isUserInteractionEnabled = false
            probe.isAccessibilityElement = false
            probe.alpha = 0
            coordinator.containerView.addSubview(probe)
            self.probe = probe
            morphLog.notice("\(push ? "push" : "pop", privacy: .public) begins, interactive \(coordinator.isInteractive), duration \(coordinator.transitionDuration), list bar \(String(describing: morph.listLeading), privacy: .public) \(String(describing: morph.listTrailing), privacy: .public), sides \(String(describing: morph.sides), privacy: .public)")
            startLink()
            let animates = coordinator.animate(alongsideTransition: { _ in
                probe.frame.origin.x = (1 - start) * Self.span
            }, completion: { [weak self] context in
                let cancelled = context.isCancelled
                MainActor.assumeIsolated {
                    probe.removeFromSuperview()
                    morphLog.notice("\(push ? "push" : "pop", privacy: .public) ends, cancelled \(cancelled)")
                    self?.settle(onWorkspace: push != cancelled)
                }
            })
            if !animates { settle(onWorkspace: push) }
        }

        @objc private func tick() {
            guard let morph else { return stopLink() }
            if morph.running, !morph.handingOff {
                // Until the transition's animation is committed the probe's layer already
                // reads its end: wait for it to move.
                guard let layer = probe?.layer, !(layer.animationKeys() ?? []).isEmpty,
                      let shown = layer.presentation() else { misses += 1; return }
                reads += 1
                let progress = WorkspaceNavMorphMath.progress(probeX: shown.frame.minX, span: Self.span)
                morph.progress = progress
                fadeBar(progress: progress)
                return
            }
            let since = CACurrentMediaTime() - settledAt
            // TabsKit never reported its circles back (another layout): stop drawing them anyway.
            if morph.handingOff, since > 0.4 { morph.end() }
            // On the workspace the stack hides the bar, after the push: it gets its alpha back
            // once it is hidden, never while it still shows over the page.
            if barFaded, let bar, bar.isHidden || bar.window == nil || since > 1.5 { restoreBar() }
            if !morph.running, !barFaded { stopLink() }
        }

        private func settle(onWorkspace: Bool) {
            guard let morph, morph.running, !morph.handingOff else { return }
            probe?.removeFromSuperview()
            probe = nil
            settledAt = CACurrentMediaTime()
            morphLog.notice("settles on the \(onWorkspace ? "workspace" : "list", privacy: .public): progress read on \(self.reads) frames, \(self.misses) without an animation")
            if onWorkspace {
                // The list's bar stays faded until the stack hides it (`tick`).
                fadeBar(progress: 1)
                morph.handOff()
                startLink()
            } else {
                morph.progress = 0
                fadeBar(progress: 0)
                morph.end()
                // The workspace is gone: the next one publishes its own sides.
                morph.sides = nil
            }
        }

        private func fadeBar(progress: CGFloat) {
            guard let bar else { return }
            let alpha = WorkspaceNavMorphMath.listBarOpacity(at: progress, reduceMotion: reduceMotion)
            if abs(bar.alpha - alpha) > 0.001 { bar.alpha = alpha }
            barFaded = alpha < 1
        }

        private func restoreBar() {
            guard barFaded else { return }
            bar?.alpha = 1
            barFaded = false
        }

        private func startLink() {
            guard link == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        private func stopLink() {
            link?.invalidate()
            link = nil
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
            morphLog.notice("list bar items: leading \(leadingItems.count) \(String(describing: leading), privacy: .public), trailing \(trailingItems.count) \(String(describing: trailing), privacy: .public)")
            #if DEBUG
            if leading == nil || trailing == nil { morphLog.notice("list bar: \(Self.dump(bar), privacy: .public)") }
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
