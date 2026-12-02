public import AppKit
public import CmuxNextPages

/// Where the New Tab spare waits for Cmd-T: in its target pane's content host itself (tabs-keep-speed, cmux#71602).
///
/// Cmd-T's `install.add` is AppKit moving the warm spare from the pool's parking view, a child of the window's
/// content view, into its pane's content host: 3.3-4.1 ms p50 idle, in the key's turn (bench run 0f868d45), where a
/// page already in the host shows in under 0.3 ms (`PaneContentView.install`'s already-there path: a frame and a
/// reorder, no move). On, the pool moves the ready spare (prepared for the pane, pictured, no prefetch running) into
/// the target pane's content host at a quiet moment, so that move is paid then and the key's turn moves no view.
/// It waits there as in the parking view: far outside the host's bounds (it keeps drawing, takes no hover, click or
/// key), out of the accessibility tree, and parked away to its pacer and liveness (``AgentPaneView/isStagedAway``).
///
/// Off by default: `debug.new_tab` `capacity` with `stage` turns it on, so one build benches both. The pool takes the
/// spare back to its parking view before it refits it to another size, and on a window change; a context change
/// prepares it again there.
@MainActor
public final class AgentPaneSpareStage {
    public var isOn = false
    /// The content host the spare waits in now.
    public private(set) weak var host: NSView?
    private weak var view: AgentPaneView?
    /// The parking view the staged spare came from (``release(_:)`` takes it back there).
    private weak var parking: NSView?
    /// The spare's own identifier while the stage marks it (``AgentPaneView/isStagedAway``).
    private var identifier: NSUserInterfaceItemIdentifier?

    public init() {}

    /// Whether `view` waits staged now: in `host`, or in any host when nil.
    public func holds(_ view: NSView, in host: NSView? = nil) -> Bool {
        guard let staged = self.view, staged === view, let at = self.host, staged.superview === at else { return false }
        return host.map { $0 === at } ?? true
    }

    /// Moves `view`, parked in its window's parking view, into `host` of the same window, far outside its bounds, when
    /// on and `ready`. A spare staged before goes back to that parking view first.
    public func stage(_ view: AgentPaneView, in host: NSView?, when ready: Bool) {
        guard isOn, ready, let host, !holds(view, in: host), let parking = view.superview as? PageOffscreenParking,
              let window = host.window, window === view.window else { return }
        unstage(into: parking)
        // Marked before the move: its move hooks (pacer, sight) read it as parked away, as in the parking view.
        (identifier, view.identifier) = (view.identifier, view.stagedAwayIdentifier)
        view.setAccessibilityHidden(true)
        view.autoresizingMask = []
        // Its size, far outside the host, before the move: it is never inside the host's bounds while it waits.
        view.frame = PageOffscreenParking.frame(in: host.bounds, size: view.frame.size)
        host.addSubview(view, positioned: .below, relativeTo: nil)
        (self.host, self.view, self.parking) = (host, view, parking)
    }

    /// Takes the staged spare back to `parking` when it no longer waits for the pane `host` names, or the pool's
    /// preparation for that pane is no longer `still` current.
    public func recall(unless host: NSView?, still: Bool, into parking: NSView) {
        guard self.view != nil, !still || host == nil || self.host !== host else { return }
        unstage(into: parking)
    }

    /// The pane whose content host is `host` closes: a spare staged there goes back to its parking view now, before the pane
    /// detaches its content and the host leaves the window (it would go with them, out of the pool's reach).
    public func release(_ host: NSView) {
        guard self.host === host, let parking else { return }
        unstage(into: parking)
    }

    /// Takes the staged spare back to `parking`, at its bounds as the pool parks a spare (no-op when none waits).
    public func unstage(into parking: NSView) {
        guard let view, let host, view.superview === host else { return forget() }
        forget()
        view.frame = parking.bounds
        view.autoresizingMask = [.width, .height]
        parking.addSubview(view)
    }

    /// A tab took `view`: where it waits staged, the pane shows it with no move, so its pacer and loading check
    /// hear here what the move's hooks told them (``AgentPaneView/viewDidMoveToSuperview()``).
    public func handOut(_ view: NSView) {
        guard let staged = self.view, staged === view else { return }
        forget()
        staged.transportPacer?.visibilityChanged()
        staged.loadingView.sightMayHaveChanged()
    }

    private func forget() {
        if let view {
            view.setAccessibilityHidden(false)
            if view.isStagedAway { view.identifier = identifier }
        }
        (host, view, identifier, parking) = (nil, nil, nil, nil)
    }
}

extension AgentPaneView {
    /// The New Tab spare waits staged in its pane's content host for Cmd-T (``AgentPaneSpareStage``): off screen and
    /// shown to nobody, as in a ``PageOffscreenParking``.
    var isStagedAway: Bool { identifier == stagedAwayIdentifier }

    fileprivate var stagedAwayIdentifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("cmux.newTabSpare.staged") }
}
