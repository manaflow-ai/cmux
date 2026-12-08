public import AppKit
public import CmuxNextPages
import CmuxNextWakeups

/// Renders a parked New Tab page at exact split sizes on its one renderer. The App supplies
/// geometry and ownership checks; this target owns the frame scheduling and cancellation.
@MainActor
public final class AgentPaneNewTabPrefetch {
    enum Step: Equatable {
        case render(CGSize)
        case restore
        case finished
    }

    /// Pure lifecycle decision kept beside the renderer so cancellation and stale-context paths
    /// cannot accidentally render another split size or leave the spare fitted there.
    static func step(index: Int, plan: [CGSize], valid: Bool, timedOut: Bool = false) -> Step {
        guard valid, !timedOut else { return .restore }
        guard index < plan.count else { return .finished }
        return .render(plan[index])
    }

    /// What the prefetch did since it was made (always counted: tests and `debug.new_tab` read them).
    public struct Counts: Equatable, Sendable {
        /// Prefetches started.
        public var starts = 0
        /// Renders: the parked page fitted to a split size (one layout of a page out of sight each).
        public var renders = 0
        /// Times an ended prefetch fitted the parked page back to its own size (one more such layout).
        public var restores = 0
        /// Prefetches that rendered their whole plan.
        public var finished = 0
        /// Prefetches ended early: stale context, another content generation or appearance, or the deadline.
        public var invalidated = 0

        public init() {}
    }

    public private(set) var counts = Counts()

    private var token: UUID?
    private let deadline = DemandTimer(owner: "NewTabSparePool.prefetch")
    private var restoreParking: (@MainActor () -> Void)?

    public init() {}

    public var active: Bool { token != nil }

    public func cancel() {
        token = nil
        deadline.cancel()
        let restore = restoreParking
        restoreParking = nil
        if restore != nil { counts.restores += 1 }
        restore?()
    }

    public func start(
        view: AgentPaneView,
        parking: PageOffscreenParking,
        covers: AgentPaneSpareCovers,
        frames: AgentPaneNewTabFrame,
        appearance: NSAppearance.Name?,
        generation: UInt64,
        full: CGSize,
        plan: [CGSize],
        valid: @escaping @MainActor () -> Bool,
        finished: @escaping @MainActor () -> Void,
        invalidated: @escaping @MainActor () -> Void = {}
    ) {
        guard token == nil, !plan.isEmpty else { return }
        let current = UUID()
        token = current
        counts.starts += 1
        restoreParking = { [weak parking] in parking?.fit(to: full) }
        deadline.schedule(after: .seconds(3)) { @MainActor [weak self] in
            guard let self, self.token == current else { return }
            self.cancel()
            self.counts.invalidated += 1
            invalidated()
        }
        covers.forget(view)

        func render(_ index: Int) {
            guard self.token == current, view.superview === parking else { return }
            guard valid(), frames.generation == generation,
                  view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == appearance else {
                self.cancel()
                self.counts.invalidated += 1
                invalidated()
                return
            }
            guard case let .render(size) = Self.step(index: index, plan: plan, valid: true) else {
                self.cancel()
                self.counts.finished += 1
                finished()
                return
            }
            self.counts.renders += 1
            view.isHidden = false
            view.redraw.when(view) { [weak self, weak view] in
                guard let self, let view, self.token == current, view.superview === parking else { return }
                view.redraw.rememberFrame(of: view, appearance: appearance) { render(index + 1) }
            }
            parking.fit(to: size)
        }
        render(0)
    }
}

/// Owns the attempt identity for a split prefetch.  The app supplies pane
/// geometry and context checks; this type keeps stale attempts from being
/// adopted after a focus, appearance, or generation change.
@MainActor
public final class AgentPaneSplitPrefetch {
    private let renderer = AgentPaneNewTabPrefetch()
    private var lastAttempt: [AnyHashable]?

    public init() {}

    public var active: Bool { renderer.active }
    public var counts: AgentPaneNewTabPrefetch.Counts { renderer.counts }

    public func cancel() {
        lastAttempt = nil
        renderer.cancel()
    }

    public func start(
        view: AgentPaneView,
        parking: PageOffscreenParking,
        covers: AgentPaneSpareCovers,
        frames: AgentPaneNewTabFrame,
        appearance: NSAppearance.Name?,
        generation: UInt64,
        full: CGSize,
        plan: [CGSize],
        attempt: [AnyHashable],
        valid: @escaping @MainActor () -> Bool,
        finished: @escaping @MainActor () -> Void,
        invalidated: @escaping @MainActor () -> Void = {}
    ) {
        guard !plan.isEmpty, frames.image(size: full, appearance: appearance) != nil,
              lastAttempt != attempt else { return }
        lastAttempt = attempt
        renderer.start(view: view, parking: parking, covers: covers, frames: frames,
                       appearance: appearance, generation: generation, full: full,
                       plan: plan, valid: valid, finished: finished, invalidated: invalidated)
    }
}

/// Frame operations shared by an app's parked New Tab spare and split prefetch.
@MainActor
public final class AgentPaneNewTabSpareFrames {
    private let splitPrefetch = AgentPaneSplitPrefetch()

    public init() {}

    public var active: Bool { splitPrefetch.active }
    /// What the split prefetch did since the pool was made.
    public var prefetchCounts: AgentPaneNewTabPrefetch.Counts { splitPrefetch.counts }

    /// What was done to the pages out of sight in `parking` since launch, for `debug.new_tab state` (`parked`):
    /// ``PageOffscreenParking/Counts``, ``AgentPaneNewTabPrefetch/Counts`` and the refills' makes and holds
    /// (``AgentPaneSpareRefiller/Counts``), with the size of the pane a Cmd-T fills now (`target`; 0 for none). A bench
    /// reads it before and after an action: the difference is that action's layouts of pages nobody sees and its
    /// Chromium show and hide flips.
    public func parkedReport(_ parking: PageOffscreenParking, refills: AgentPaneSpareRefiller.Counts, target: CGSize?) -> [String: Double] {
        let parked = parking.counts, splits = prefetchCounts
        return [
            "refill_makes": Double(refills.makes), "refill_held_input": Double(refills.heldForInput),
            "refill_held_open": Double(refills.heldForOpen), "target_width": Double(target?.width ?? 0), "target_height": Double(target?.height ?? 0),
            "pages": Double(parking.subviews.count), "fits": Double(parked.fits), "resizes": Double(parked.resizes),
            "pages_resized": Double(parked.pagesResized), "page_layouts": Double(parked.pageLayouts),
            "visibility_flips": Double(parked.visibilityFlips), "visibility_hides": Double(parked.hides),
            "chrome_layouts": Double(parked.chromeLayouts), "fit_ms": parked.fitMilliseconds, "flip_ms": parked.flipMilliseconds,
            "prefetch_starts": Double(splits.starts), "prefetch_renders": Double(splits.renders),
            "prefetch_restores": Double(splits.restores), "prefetch_finished": Double(splits.finished),
            "prefetch_invalidated": Double(splits.invalidated), "frame_generation": Double(AgentPaneNewTabFrame.shared.generation),
        ]
    }

    public func cancel() { splitPrefetch.cancel() }

    public func fit(
        parking: PageOffscreenParking,
        content: NSView,
        size: CGSize,
        opening: Bool,
        views: [AgentPaneView],
        snapshot: (AgentPaneView) -> Void
    ) {
        guard parking.frame == PageOffscreenParking.frame(in: content.bounds, size: size) else {
            parking.fit(to: size)
            if !opening { views.forEach(snapshot) }
            return
        }
        if !opening { views.filter { $0.redraw.newTabFrameCaptureChanged == nil }.forEach(snapshot) }
    }

    public func snapshot(
        _ view: AgentPaneView,
        parking: PageOffscreenParking,
        covers: AgentPaneSpareCovers,
        parked: @escaping () -> Bool,
        after: @escaping () -> Void
    ) {
        guard !active else { return }
        covers.capture(view, parked: { _ in parked() }) { after() }
    }

    public func prefetch(
        view: AgentPaneView,
        parking: PageOffscreenParking,
        covers: AgentPaneSpareCovers,
        frames: AgentPaneNewTabFrame,
        appearance: NSAppearance.Name?,
        generation: UInt64,
        full: CGSize,
        plan: [CGSize],
        attempt: [AnyHashable],
        valid: @escaping @MainActor () -> Bool,
        finished: @escaping @MainActor () -> Void,
        invalidated: @escaping @MainActor () -> Void = {}
    ) {
        splitPrefetch.start(view: view, parking: parking, covers: covers, frames: frames,
                            appearance: appearance, generation: generation, full: full,
                            plan: plan, attempt: attempt, valid: valid,
                            finished: finished, invalidated: invalidated)
    }
}
