public import AppKit
public import CmuxNextPages
import CmuxNextWakeups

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
    /// The parking view the staged spare came from, where it goes back when its pane's host leaves the window.
    private weak var parking: NSView?
    /// Hears the staged spare leave its window (its pane closed or moved away) and takes it back to `parking`.
    private var sentinel: StagedLeaveSentinel?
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
        let sentinel = StagedLeaveSentinel(window: window) { [weak self] in
            // Next turn: AppKit is mid-removal of the host's subtree now; the spare goes back before any idle work.
            MainDelivery().later { [weak self] in self?.leftWindow() }
        }
        view.addSubview(sentinel)
        self.sentinel = sentinel
    }

    /// The staged spare's pane host left the window: back to the parking view at once, not at the next layout settle.
    func leftWindow() {
        guard let parking, let view, view.window !== parking.window || parking.window == nil else { return }
        unstage(into: parking)
    }

    /// Takes the staged spare back to `parking` when it no longer waits for the pane `host` names, or the pool's
    /// preparation for that pane is no longer `still` current.
    public func recall(unless host: NSView?, still: Bool, into parking: NSView) {
        guard self.view != nil, !still || host == nil || self.host !== host else { return }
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
        sentinel?.removeFromSuperview()
        sentinel = nil
        if let view {
            view.setAccessibilityHidden(false)
            if view.isStagedAway { view.identifier = identifier }
        }
        (host, view, identifier, parking) = (nil, nil, nil, nil)
    }
}

/// A zero-size, hidden child of the staged spare: AppKit tells it when the spare's window changes, which the spare
/// itself (``AgentPaneView``) has no hook for without growing its file.
final class StagedLeaveSentinel: NSView {
    private weak var stagedWindow: NSWindow?
    private let left: () -> Void

    init(window: NSWindow, left: @escaping () -> Void) {
        (stagedWindow, self.left) = (window, left)
        super.init(frame: .zero)
        isHidden = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== stagedWindow { left() }
    }
}

extension AgentPaneView {
    /// The New Tab spare waits staged in its pane's content host for Cmd-T (``AgentPaneSpareStage``): off screen and
    /// shown to nobody, as in a ``PageOffscreenParking``.
    var isStagedAway: Bool { identifier == stagedAwayIdentifier }

    fileprivate var stagedAwayIdentifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier("cmux.newTabSpare.staged") }
}
