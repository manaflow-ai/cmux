public import AppKit
public import CmuxNextPages
public import CmuxNextWakeups

/// Renders a parked New Tab page at exact split sizes on its one renderer. The App supplies
/// geometry and ownership checks; this target owns the frame scheduling and cancellation.
///
/// Each render fits the parked page to another size: a layout of a page nobody sees, and for a Chromium page a
/// show and a hide (its view and child window unhidden for the frame). So a render runs only in a turn its owner
/// gives it (`turn`: the pool's turns at rest, ``AgentPaneParkedWork``), one render per turn, and ending a prefetch
/// lays nothing out: the page keeps the size of its last render until the owner's next turn at rest fits it back,
/// or until a pane takes it and sizes it. Before, ``cancel()`` fitted the page back in its caller's turn, which was
/// a Cmd-T's own turn when the key came during a prefetch (64 to 90 ms of it, scroll lane 2026-12-08).
@MainActor
public final class AgentPaneNewTabPrefetch {
    /// Runs its work in a later turn the owner picks (the pool: a turn at rest), or never when the owner dropped it.
    public typealias Turn = @MainActor (@escaping @MainActor () -> Void) -> Void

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
        /// Prefetches that ended with the parked page at a split size: its owner's next turn at rest fits it back
        /// (one more such layout), unless a pane took the page first.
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
    /// The running prefetch left the parked page at a split size.
    private var rendered = false

    public init() {}

    public var active: Bool { token != nil }

    /// Ends the prefetch. Lays nothing out (see the type's note): safe in any turn, a key's too.
    public func cancel() {
        guard token != nil else { return }
        token = nil
        deadline.cancel()
        if rendered { counts.restores += 1 }
        rendered = false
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
        turn: @escaping Turn = { $0() },
        valid: @escaping @MainActor () -> Bool,
        finished: @escaping @MainActor () -> Void,
        invalidated: @escaping @MainActor () -> Void = {}
    ) {
        guard token == nil, !plan.isEmpty else { return }
        let current = UUID()
        token = current
        counts.starts += 1
        rendered = false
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
            self.rendered = size != full // the plan's last render is the page's own size again
            view.isHidden = false
            view.redraw.when(view) { [weak self, weak view] in
                guard let self, let view, self.token == current, view.superview === parking else { return }
                // The next size, or the end, in a later turn of the owner's: never in this frame's callback.
                view.redraw.rememberFrame(of: view, appearance: appearance, frames: frames) { turn { render(index + 1) } }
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

    /// Ends a running prefetch (no layout). Its attempt stays noted: the same page, sizes, appearance and content
    /// are not rendered again, so a prefetch that input or a deadline ended costs its renders once, not once per
    /// turn at rest. A change of any of them is another attempt.
    public func cancel() { renderer.cancel() }

    /// The pool dropped its pages: the next page starts with no attempt noted.
    public func forget() {
        lastAttempt = nil
        renderer.cancel()
    }

    /// Whether a prefetch started.
    @discardableResult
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
        turn: @escaping AgentPaneNewTabPrefetch.Turn = { $0() },
        valid: @escaping @MainActor () -> Bool,
        finished: @escaping @MainActor () -> Void,
        invalidated: @escaping @MainActor () -> Void = {}
    ) -> Bool {
        guard !renderer.active, !plan.isEmpty, frames.picture(size: full, appearance: appearance, screen: view.model.newTab) != nil,
              lastAttempt != attempt else { return false }
        lastAttempt = attempt
        renderer.start(view: view, parking: parking, covers: covers, frames: frames,
                       appearance: appearance, generation: generation, full: full,
                       plan: plan, turn: turn, valid: valid, finished: finished, invalidated: invalidated)
        return renderer.active
    }
}
