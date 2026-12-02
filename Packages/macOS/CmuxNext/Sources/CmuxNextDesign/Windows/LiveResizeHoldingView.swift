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
open class LiveResizeHoldingView: NSView {
    /// Whether the view keeps its size through a live resize now: parked (``ParkingContainer``) and not hidden.
    open var holdsSizeInLiveResize: Bool { (self as? any ParkingContainer)?.isParkedOffScreen == true && !isHidden }

    /// A live resize changed the superview's size while the view held its own.
    private var isHoldingSize = false
    /// The view's live resize ended (`viewDidEndLiveResize`) and no new one started: a later layout holds nothing.
    private var liveResizeEnded = false

    // Not isolated, so a subclass's `nonisolated deinit` (WorkspaceContentView, cx-t7hu) overrides the same isolation.
    nonisolated deinit {}

    override open func resize(withOldSuperviewSize oldSize: NSSize) {
        guard holdsSizeInLiveResize else {
            isHoldingSize = false
            return super.resize(withOldSuperviewSize: oldSize)
        }
        if window?.inLiveResize == true, !liveResizeEnded {
            isHoldingSize = true
            return
        }
        // A hold whose end never came (no `viewDidEndLiveResize`): autoresizing adds only this change to the old size.
        if isHoldingSize { takeHeldSize() } else { super.resize(withOldSuperviewSize: oldSize) }
    }

    override open func viewWillStartLiveResize() {
        super.viewWillStartLiveResize()
        liveResizeEnded = false
    }

    override open func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        liveResizeEnded = true
        guard isHoldingSize else { return }
        if holdsSizeInLiveResize { takeHeldSize() } else { isHoldingSize = false }
    }

    /// The size held through the live resize: the superview's, as `addPrewarmedSubview` gives it.
    private func takeHeldSize() {
        isHoldingSize = false
        guard let superview, frame.size != superview.bounds.size else { return }
        setFrameSize(superview.bounds.size)
    }
}
