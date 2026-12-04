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
    /// The last push or pop as it showed, frame by frame (the log and the DEBUG probe).
    @ObservationIgnored public internal(set) var lastTrace: WorkspaceNavMorphTrace?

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
        #if DEBUG
        WorkspaceNavMorphProbe(morph: morph)
        #endif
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
        /// The transition being followed, held until it ends: its finger (an interactive pop)
        /// and its clock are the progress when no layer carries its animation.
        private var coordinator: UIViewControllerTransitionCoordinator?
        /// The workspace page's view in the transition's container: its place is the progress
        /// when the probe carries no animation.
        private weak var page: UIView?
        private var pushing = true
        /// When the transition's animations began (its alongside block ran, else when it was
        /// found), and where the clock picks up after the finger lets go of an interactive pop.
        private var clockStart: CFTimeInterval?
        private var clockFrom: CGFloat = 0
        private var clockTo: CGFloat = 1
        private var clockDuration: CFTimeInterval = 0.5
        /// The stack's bar while the list's title and buttons fade under the morph.
        private weak var bar: UINavigationBar?
        /// The list's own bar buttons, to read how much of them shows (`listBarShown`).
        private var listItemViews: [Weak] = []
        private var barFaded = false
        /// The list's bar fades on the push's own animation in the render server (`rideBar`):
        /// the frames leave it alone.
        private var barRides = false
        private static let barFadeKey = "cmux.navmorph.listBarFade"
        private var reduceMotion = false
        private var settledAt: CFTimeInterval = 0
        private var trace: WorkspaceNavMorphTrace?

        struct Weak { weak var view: UIView? }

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
            mark("didAppear")
            settle(onWorkspace: true)
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            mark("didDisappear")
            settle(onWorkspace: false)
            if morph?.running != true { restoreBar() }
        }

        private var begunAt: CFTimeInterval = 0

        /// DEBUG: one event of the transition being followed, at its ms from the start.
        private func mark(_ event: @autoclosure () -> String) {
            #if DEBUG
            guard trace != nil else { return }
            trace?.events.append("\(Int((CACurrentMediaTime() - begunAt) * 1000)):\(event())")
            #endif
        }

        /// A push from the list's root or a pop back to it, animated: follow it.
        private func follow(push: Bool) {
            guard let morph, let navigation = navigationController else {
                morphLog.notice("\(push ? "push" : "pop", privacy: .public) not followed: no navigation controller")
                return
            }
            guard let coordinator = navigation.transitionCoordinator, coordinator.isAnimated,
                  let root = navigation.viewControllers.first,
                  coordinator.viewController(forKey: push ? .from : .to) === root else {
                morphLog.notice("\(push ? "push" : "pop", privacy: .public) not followed: coordinator \(navigation.transitionCoordinator != nil), animated \(navigation.transitionCoordinator?.isAnimated ?? false)")
                return
            }
            if push { readListBar(root.navigationItem, bar: navigation.navigationBar, into: morph) }
            reduceMotion = UIAccessibility.isReduceMotionEnabled
            pushing = push
            let start: CGFloat = push ? 0 : 1
            morph.begin(progress: start)
            trace = WorkspaceNavMorphTrace(push: push)
            begunAt = CACurrentMediaTime()
            mark("begin(int=\(coordinator.isInteractive ? 1 : 0),dur=\(Int(coordinator.transitionDuration * 1000)),bar=\(listItemViews.count),inBar=\(listItemViews.compactMap(\.view).filter { $0.isDescendant(of: navigation.navigationBar) }.count))")
            self.coordinator = coordinator
            page = coordinator.view(forKey: push ? .to : .from)
            // The clock starts now unless the alongside block runs later, when the transition's
            // animations begin (an alongside block added after they began runs at once, with no
            // animation: the probe then never moves, and the page or the clock tells instead).
            clockStart = CACurrentMediaTime()
            clockFrom = start
            clockTo = 1 - start
            clockDuration = max(coordinator.transitionDuration, 0.1)
            bar = navigation.navigationBar
            barRides = false
            fadeBar(progress: start)
            probe?.removeFromSuperview()
            let probe = UIView(frame: CGRect(x: start * Self.span, y: 0, width: 1, height: 1))
            probe.isUserInteractionEnabled = false
            probe.isAccessibilityElement = false
            probe.alpha = 0
            coordinator.containerView.addSubview(probe)
            self.probe = probe
            morphLog.notice("\(push ? "push" : "pop", privacy: .public) begins, interactive \(coordinator.isInteractive), duration \(coordinator.transitionDuration), curve \(coordinator.completionCurve.rawValue), list bar \(String(describing: morph.listLeading), privacy: .public) \(String(describing: morph.listTrailing), privacy: .public), sides \(String(describing: morph.sides), privacy: .public)")
            startLink()
            coordinator.notifyWhenInteractionChanges { [weak self] context in
                let cancelled = context.isCancelled
                let done = context.percentComplete
                MainActor.assumeIsolated { self?.fingerLifted(cancelled: cancelled, percentComplete: done) }
            }
            let interactive = coordinator.isInteractive
            let duration = coordinator.transitionDuration
            let animates = coordinator.animate(alongsideTransition: { [weak self] _ in
                probe.frame.origin.x = (1 - start) * Self.span
                MainActor.assumeIsolated {
                    self?.clockStart = CACurrentMediaTime()
                    self?.mark("alongside(keys=\(probe.layer.animationKeys()?.count ?? 0))")
                    if push, !interactive { self?.rideBar(like: probe, duration: duration) }
                }
            }, completion: { [weak self] context in
                let cancelled = context.isCancelled
                MainActor.assumeIsolated {
                    self?.mark("completion(c=\(cancelled ? 1 : 0))")
                    probe.removeFromSuperview()
                    morphLog.notice("\(push ? "push" : "pop", privacy: .public) ends, cancelled \(cancelled)")
                    self?.settle(onWorkspace: push != cancelled, cancelled: cancelled)
                }
            })
            if !animates {
                morphLog.notice("\(push ? "push" : "pop", privacy: .public): the alongside animation was not queued")
                settle(onWorkspace: push)
            }
        }

        /// An interactive pop's finger let go: the rest runs on the clock, from where it was to
        /// the list (or back to the workspace when cancelled).
        private func fingerLifted(cancelled: Bool, percentComplete: CGFloat) {
            mark("lift(c=\(cancelled ? 1 : 0),pc=\(Int(percentComplete * 100)))")
            guard let morph, morph.running, !morph.handingOff else { return }
            let pop = !pushing
            let done = min(max(percentComplete, 0), 1)
            clockFrom = morph.progress
            clockTo = cancelled ? (pop ? 1 : 0) : (pop ? 0 : 1)
            clockDuration = max((coordinator?.transitionDuration ?? 0.35) * Double(cancelled ? done : 1 - done), 0.12)
            clockStart = CACurrentMediaTime()
        }

        /// Where the transition is now, and what said so: the probe riding it, else the page's
        /// own place, else the finger, else the clock. Nil before its animations begin.
        private func readProgress() -> (progress: CGFloat, source: WorkspaceNavMorphTrace.Source)? {
            // Until the transition's animation is committed a layer already reads its end:
            // only a layer that carries an animation tells where it is.
            func moving(_ view: UIView?) -> CALayer? {
                guard let layer = view?.layer, !(layer.animationKeys() ?? []).isEmpty else { return nil }
                return layer.presentation()
            }
            if let shown = moving(probe) {
                return (WorkspaceNavMorphMath.progress(probeX: shown.frame.minX, span: Self.span), .probe)
            }
            // The push moves the page or a view that holds it: read where the page shows, through
            // the presentation tree, while any layer from it up to the container is animating.
            if let page, let container = coordinator?.containerView, page.isDescendant(of: container) {
                var view: UIView? = page
                var animating = false
                while let current = view, current !== container, !animating {
                    animating = !(current.layer.animationKeys() ?? []).isEmpty
                    view = current.superview
                }
                if animating, let shown = page.layer.presentation(), let box = container.layer.presentation() {
                    let x = shown.convert(shown.bounds, to: box).minX
                    return (WorkspaceNavMorphMath.progress(pageX: x, width: container.bounds.width), .page)
                }
            }
            if let coordinator, coordinator.isInteractive {
                let done = min(max(coordinator.percentComplete, 0), 1)
                return (pushing ? done : 1 - done, .finger)
            }
            guard let clockStart else { return nil }
            let t = min(max((CACurrentMediaTime() - clockStart) / clockDuration, 0), 1)
            // A critically damped spring, settled by the transition's end, like UIKit's push.
            let w = 7.0
            let eased = CGFloat(1 - (1 + w * t) * exp(-w * t)) / CGFloat(1 - (1 + w) * exp(-w))
            return (clockFrom + (clockTo - clockFrom) * min(eased, 1), .clock)
        }

        @objc private func tick() {
            guard let morph else { return stopLink() }
            if morph.running, !morph.handingOff {
                guard let read = readProgress() else {
                    trace?.misses += 1
                    mark("miss")
                    return
                }
                morph.progress = read.progress
                if !barRides { fadeBar(progress: read.progress) }
                trace?.frames.append(.init(progress: read.progress, listBar: listBarShown(), source: read.source,
                                          at: Int((CACurrentMediaTime() - begunAt) * 1000)))
                #if DEBUG
                if trace?.note.isEmpty == true, (trace?.frames.count ?? 0) >= 2 { trace?.note = describeListBar() }
                #endif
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

        private func settle(onWorkspace: Bool, cancelled: Bool = false) {
            guard let morph, morph.running, !morph.handingOff else { return }
            mark("settle(\(onWorkspace ? "ws" : "list"),bar=\(String(format: "%.2f", Double(bar?.alpha ?? -1))),hid=\(bar?.isHidden == true ? 1 : 0))")
            probe?.removeFromSuperview()
            probe = nil
            coordinator = nil
            barRides = false
            settledAt = CACurrentMediaTime()
            if var trace {
                trace.finished = true
                trace.cancelled = cancelled
                morph.lastTrace = trace
                morphLog.notice("settles on the \(onWorkspace ? "workspace" : "list", privacy: .public): \(trace.summary, privacy: .public)")
                self.trace = nil
            }
            if onWorkspace {
                // The list's bar stays faded until the stack hides it (`tick`).
                fadeBar(progress: 1)
                morph.handOff()
                startLink()
            } else {
                morph.progress = 0
                bar?.layer.removeAnimation(forKey: Self.barFadeKey)
                fadeBar(progress: 0)
                morph.end()
                // The workspace is gone: the next one publishes its own sides.
                morph.sides = nil
            }
        }

        /// A push: the list's bar fades in the render server, on the curve, clock and start of the
        /// push's own animation (the probe's, added this transaction), so it leaves with the page
        /// on every frame the page moves, drawn by the app or not. A cold first open stalls the
        /// app's main thread for most of the push: the frames then came too late to fade it, and
        /// it stayed up over the page until the push ended, then went at once (run2, 32675c62).
        private func rideBar(like probe: UIView, duration fallback: TimeInterval) {
            guard let bar, let key = probe.layer.animationKeys()?.first,
                  let motion = probe.layer.animation(forKey: key) else {
                mark("ride(none)")
                return
            }
            let curve: WorkspaceNavMorphCurve
            if let spring = motion as? CASpringAnimation {
                curve = .spring(mass: Double(spring.mass), stiffness: Double(spring.stiffness),
                                damping: Double(spring.damping), initialVelocity: Double(spring.initialVelocity))
            } else if let timing = motion.timingFunction {
                var c1: [Float] = [0, 0]
                var c2: [Float] = [0, 0]
                timing.getControlPoint(at: 1, values: &c1)
                timing.getControlPoint(at: 2, values: &c2)
                curve = .bezier(c1: CGPoint(x: CGFloat(c1[0]), y: CGFloat(c1[1])), c2: CGPoint(x: CGFloat(c2[0]), y: CGFloat(c2[1])))
            } else if motion is CABasicAnimation {
                curve = .bezier(c1: .zero, c2: CGPoint(x: 1, y: 1))
            } else {
                curve = .clock
            }
            let duration = motion.duration > 0 ? motion.duration : max(fallback, 0.1)
            let frames = WorkspaceNavMorphMath.listBarFade(curve: curve, duration: duration, reduceMotion: reduceMotion)
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.keyTimes = frames.map { NSNumber(value: $0.time) }
            fade.values = frames.map { NSNumber(value: Float($0.opacity)) }
            fade.calculationMode = .linear
            fade.duration = duration
            fade.speed = motion.speed
            fade.timeOffset = motion.timeOffset
            fade.fillMode = .backwards
            // Unset, both begin when this transaction commits; set, it is in the probe's time.
            if motion.beginTime != 0 {
                fade.beginTime = bar.layer.convertTime(probe.layer.convertTime(motion.beginTime, to: nil), from: nil)
            }
            UIView.performWithoutAnimation { bar.alpha = 0 }
            bar.layer.add(fade, forKey: Self.barFadeKey)
            barRides = true
            barFaded = true
            mark("ride(\(String(describing: type(of: motion)).prefix(18)),d=\(Int(duration * 1000)))")
        }

        private func fadeBar(progress: CGFloat) {
            guard let bar else { return }
            let alpha = WorkspaceNavMorphMath.listBarOpacity(at: progress, reduceMotion: reduceMotion)
            if abs(bar.alpha - alpha) > 0.001 { bar.alpha = alpha }
            barFaded = alpha < 1
        }

        private func restoreBar() {
            guard barFaded else { return }
            bar?.layer.removeAnimation(forKey: Self.barFadeKey)
            bar?.alpha = 1
            barFaded = false
        }

        /// How much of the list's bar is on screen now: its buttons' (else the bar's) opacity on
        /// screen, every view up to the window: an animating layer as it is drawn this frame
        /// (UIKit's own fades), else the value set on it (this frame's `fadeBar`).
        private func listBarShown() -> CGFloat {
            func shown(_ view: UIView) -> CGFloat {
                guard view.window != nil else { return 0 }
                var opacity: CGFloat = 1
                var current: UIView? = view
                while let layerView = current {
                    if layerView.isHidden { return 0 }
                    let layer = layerView.layer
                    let animating = !(layer.animationKeys() ?? []).isEmpty
                    opacity *= CGFloat((animating ? layer.presentation() : nil)?.opacity ?? layer.opacity)
                    current = layerView.superview
                }
                return opacity
            }
            let items = listItemViews.compactMap(\.view)
            if !items.isEmpty { return items.map(shown).max() ?? 0 }
            return bar.map(shown) ?? 0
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
        /// Their views are kept to read how much of the list's bar shows (`listBarShown`).
        private func readListBar(_ item: UINavigationItem, bar: UINavigationBar, into morph: WorkspaceNavMorph) {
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
            var leadingView: CGRect?
            var trailingViews: CGRect?
            var views: [Weak] = []
            func visit(_ view: UIView) {
                guard !view.isHidden, view.alpha > 0.01 else { return }
                let frame = view.convert(view.bounds, to: nil)
                if view.accessibilityLabel == "Teams", frame.width >= 30 {
                    leadingView = leadingView ?? frame
                    views.append(Weak(view: view))
                    return
                }
                if let id = view.accessibilityIdentifier,
                   ["workspaces.filter", "workspaces.viewOptions", "workspaces.new"].contains(id), frame.width >= 30 {
                    trailingViews = trailingViews.map { $0.union(frame) } ?? frame
                    views.append(Weak(view: view))
                    return
                }
                view.subviews.forEach(visit)
            }
            visit(bar)
            listItemViews = views
            leading = leading ?? leadingView
            trailing = trailing ?? trailingViews
            // The bar's items reach under the status bar or off screen only in a layout we don't
            // know: grow the circle in place then.
            let screen = window.bounds
            morph.listLeading = leading.flatMap { screen.contains($0) ? $0 : nil }
            morph.listTrailing = trailing.flatMap { screen.contains($0) ? $0 : nil }
            morphLog.notice("list bar items: leading \(leadingItems.count) \(String(describing: leading), privacy: .public), trailing \(trailingItems.count) \(String(describing: trailing), privacy: .public), \(views.count) views")
            #if DEBUG
            if leading == nil || trailing == nil || views.isEmpty { morphLog.notice("list bar: \(Self.dump(bar), privacy: .public)") }
            #endif
        }

        #if DEBUG
        /// Halfway through: the bar, the list's buttons and every other copy of them on screen
        /// (a transition can draw them outside the bar), each with its opacity on screen.
        private func describeListBar() -> String {
            func name(_ view: UIView) -> String { String(String(describing: type(of: view)).prefix(22)) }
            func effective(_ view: UIView) -> String {
                var opacity: CGFloat = 1
                var current: UIView? = view
                while let v = current {
                    if v.isHidden { return "hid" }
                    let animating = !(v.layer.animationKeys() ?? []).isEmpty
                    opacity *= CGFloat((animating ? v.layer.presentation() : nil)?.opacity ?? v.layer.opacity)
                    current = v.superview
                }
                return String(format: "%.2f", Double(opacity))
            }
            var parts: [String] = []
            if let bar { parts.append("bar a=\(String(format: "%.2f", Double(bar.alpha))) eff=\(effective(bar)) win=\(bar.window != nil ? 1 : 0)") }
            let known = listItemViews.compactMap(\.view)
            if let first = known.first {
                var chain: [String] = []
                var current: UIView? = first.superview
                while let v = current, chain.count < 6 {
                    chain.append(name(v) + (v.alpha < 1 ? "@\(String(format: "%.2f", Double(v.alpha)))" : ""))
                    current = v.superview
                }
                parts.append("item eff=\(effective(first)) inBar=\(bar.map { first.isDescendant(of: $0) } == true ? 1 : 0) up=\(chain.joined(separator: ">"))")
            }
            var copies: [String] = []
            func visit(_ view: UIView, depth: Int) {
                guard depth < 40, copies.count < 4 else { return }
                let frame = view.convert(view.bounds, to: nil)
                let label = view.accessibilityLabel ?? ""
                let id = view.accessibilityIdentifier ?? ""
                let cls = name(view)
                let isItem = label == "Teams" || ["workspaces.filter", "workspaces.viewOptions", "workspaces.new"].contains(id)
                let isCopy = (cls.contains("Snapshot") || cls.contains("Portal") || cls.contains("Transition"))
                    && frame.minY < 140 && frame.height < 200 && frame.width > 40
                if (isItem && !known.contains(where: { $0 === view })) || isCopy {
                    copies.append("\(cls)\(label.isEmpty ? "" : "[\(label)]") y=\(Int(frame.minY)) w=\(Int(frame.width)) eff=\(effective(view))")
                }
                view.subviews.forEach { visit($0, depth: depth + 1) }
            }
            if let window = view.window { visit(window, depth: 0) }
            if !copies.isEmpty { parts.append("other=" + copies.joined(separator: ";")) }
            return parts.joined(separator: " | ")
        }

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
#if DEBUG
/// UI tests only (`-cmux-mobile-navmorph-probe`): one accessibility element on the window,
/// `workspaces.navmorph.probe`, whose value is the last push or pop between the list and a
/// workspace as it showed (`WorkspaceNavMorphTrace.summary`), or "none". The hand-off happens in
/// a few hundred milliseconds, faster than a UI test can query, so the app keeps it for the
/// test to read after the transition.
struct WorkspaceNavMorphProbe: View {
    static let isEnabled = CommandLine.arguments.contains("-cmux-mobile-navmorph-probe")
    let morph: WorkspaceNavMorph

    var body: some View {
        if Self.isEnabled {
            Installer(morph: morph).frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private struct Installer: UIViewRepresentable {
        let morph: WorkspaceNavMorph
        func makeUIView(context: Context) -> InstallerView { InstallerView(morph: morph) }
        func updateUIView(_ view: InstallerView, context: Context) {}
    }

    /// Puts one probe on its window (above everything, no touches).
    final class InstallerView: UIView {
        weak var morph: WorkspaceNavMorph?

        init(morph: WorkspaceNavMorph) {
            self.morph = morph
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let window, let morph else { return }
            if let probe = window.subviews.compactMap({ $0 as? ProbeView }).first {
                probe.morph = morph
                return
            }
            let probe = ProbeView(frame: CGRect(x: 0, y: 0, width: 2, height: 2))
            probe.morph = morph
            window.addSubview(probe)
        }
    }

    final class ProbeView: UIView {
        weak var morph: WorkspaceNavMorph?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = true
            accessibilityIdentifier = "workspaces.navmorph.probe"
            accessibilityLabel = "Nav morph probe"
            accessibilityTraits = .staticText
        }

        required init?(coder: NSCoder) { nil }

        override var accessibilityValue: String? {
            get { morph?.lastTrace.map { $0.summary + " || " + $0.detail } ?? "none" }
            set {}
        }
    }
}
#endif
#endif
