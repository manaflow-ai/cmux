public import AppKit

/// The place of a tab whose content is made right after its key's frame: a new terminal tab's stand-in, whose Ghostty
/// surface, host view and session wait for that frame (`AfterKeyFrameGate`). In the key's frame the pane had nothing
/// to show for it, so it dropped the tab it showed and showed its bare ground, then the new terminal's ground with no
/// text and no cursor, until that terminal's first frame. This view stands for the content that comes: it draws
/// nothing and says it waits for its first paint, so the pane's hold (``PanePaintHold``) keeps what the pane showed.
/// When the terminal is made it takes this place, and the hold goes on to it with the same picture kept, until the
/// terminal's first frame or the hold's usual limit.
///
/// It never paints. What waits for it is answered when it leaves its pane (its content took its place, or the pane
/// went), so nothing waits for it past its hold. It is hidden in its pane: it is never a picture to keep, so content
/// that takes the place of one that kept nothing (a pane whose hold was refused, or ended at its limit) shows at once.
@MainActor
public final class PaneStandInPlace: NSView, PaneFirstPaintGated {
    private var waiters: [() -> Void] = []

    /// A place for a pane that shows a tab now (`showsATab`) and whose selected tab's content waits for its key's
    /// frame (`waits`). Nil otherwise: a pane with nothing to keep shows its ground, as before.
    public static func keeping(_ showsATab: Bool, waits: Bool) -> NSView? {
        showsATab && waits ? PaneStandInPlace() : nil
    }

    public var awaitsFirstPaint: Bool { true }

    public func whenFirstPainted(_ body: @escaping () -> Void) {
        waiters.append(body)
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        guard superview == nil else { return isHidden = true }
        let waiting = waiters
        waiters = []
        waiting.forEach { $0() }
    }
}
