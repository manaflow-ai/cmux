public import AppKit

/// A view that, while ``holdsSizeInLiveResize`` (by default: a ``ParkingContainer`` parked out of sight and not hidden,
/// one built ahead with `addPrewarmedSubview`), keeps its size through a person's live resize of its window and takes
/// its superview's size once, at the end.
///
/// The next Cmd-N's workspace view (`WindowController.reservedContent`) followed every step of a window-edge drag
/// before, laid out in each (0.65 ms p50), and its New Tab page drew a frame out of sight at each new size: Chromium
/// showed and hid that page mid-drag, and the hide evicted another page's kept frame (page-sync fix 2,
/// ps-ps-chr-D-s1). A view shown during the resize (the predicate false again) drops the hold; whoever showed it sized
/// it. The hold runs from the view's own `viewWillStartLiveResize` to its `viewDidEndLiveResize`, not by
/// `inLiveResize` alone: the drag's last layout can come after the end while the window still reports the resize.
/// Through it the view's autoresizing mask is empty, as `withdraw` parks a hidden workspace: in a window whose layout
/// engine sizes its views, AppKit sets a frame-based subview's frame from its autoresizing-mask constraints in the
/// layout pass, not through `resize(withOldSuperviewSize:)` (#72708 review), so declining that call alone would hold
/// only where no engine runs.
open class LiveResizeHoldingView: NSView {
    /// Whether the view keeps its size through a live resize now: parked (``ParkingContainer``) and not hidden.
    open var holdsSizeInLiveResize: Bool { (self as? any ParkingContainer)?.isParkedOffScreen == true && !isHidden }

    /// A live resize changed the superview's size while the view held its own.
    private var isHoldingSize = false
    /// The view's live resize ended (`viewDidEndLiveResize`) and no new one started: a later layout holds nothing.
    private var liveResizeEnded = false
    /// The autoresizing mask the hold emptied at the drag's start, to give back at its end; nil outside a hold, and
    /// once anyone else sets the mask in the drag (`WindowRootView.show`, `withdraw`, `arrangeOnScreen`): theirs stays,
    /// empty included (#72708 review).
    private var heldMask: AutoresizingMask?

    override open var autoresizingMask: AutoresizingMask {
        didSet { heldMask = nil }
    }

    // Not isolated, so a subclass's `nonisolated deinit` (WorkspaceContentView, cx-t7hu) overrides the same isolation.
    nonisolated deinit {}

    override open func resize(withOldSuperviewSize oldSize: NSSize) {
        guard holdsSizeInLiveResize else {
            dropHold()
            return super.resize(withOldSuperviewSize: oldSize)
        }
        if window?.inLiveResize == true, !liveResizeEnded {
            isHoldingSize = true
            return
        }
        // A hold whose end never came (no `viewDidEndLiveResize`) takes the superview's whole size: autoresizing would
        // add only this change to the held size.
        if isHoldingSize || heldMask != nil { takeHeldSize() } else { super.resize(withOldSuperviewSize: oldSize) }
    }

    override open func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        liveResizeEnded = false
        guard holdsSizeInLiveResize, heldMask == nil else { return }
        let mask = autoresizingMask
        autoresizingMask = []
        heldMask = mask
    }

    override open func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        liveResizeEnded = true
        guard isHoldingSize || heldMask != nil else { return }
        if holdsSizeInLiveResize { takeHeldSize() } else { dropHold() }
    }

    /// The size held through the live resize: the superview's, as `addPrewarmedSubview` gives it, then the mask back.
    private func takeHeldSize() {
        isHoldingSize = false
        if let superview, frame.size != superview.bounds.size { setFrameSize(superview.bounds.size) }
        giveMaskBack()
    }

    /// Shown (or hidden) in the drag: whoever showed it sized it, so only the mask goes back.
    private func dropHold() {
        isHoldingSize = false
        giveMaskBack()
    }

    /// The emptied mask back; nothing when anyone else set the mask since (``heldMask`` is nil then).
    private func giveMaskBack() {
        guard let mask = heldMask else { return }
        heldMask = nil
        autoresizingMask = mask
    }
}
