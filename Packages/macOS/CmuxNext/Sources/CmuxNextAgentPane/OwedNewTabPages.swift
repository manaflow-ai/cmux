public import AppKit
import CmuxNextDesign

extension AgentPaneView {
    /// Runs `body` once this page drew the screen whose context it took (``owesNewTabFrame``): now when it owes none,
    /// else when its debt is paid, by its frame or at its limit (``AgentPaneNewTabOwedFrame/limit``). A debt a newer
    /// context replaced is paid by that one's frame.
    public func whenNewTabFramePaid(_ body: @escaping () -> Void) {
        guard owesNewTabFrame else { return body() }
        model.newTabOwedFrame.paidWaiters.append(body)
    }
}

/// The New Tab pages in `root`'s shown part that took another screen's context and have not drawn it
/// (``AgentPaneView/owesNewTabFrame``). Such a page counts as painted, but its remembered picture went with the
/// context, and a move into another pane keeps it out of the pane until it drew (``AgentPaneView/coverMove(in:size:limit:keepsDrawnFrame:mark:)``):
/// shown now, its pane is its bare ground. The made-ahead workspace of a New Workspace key is such a case: its page took
/// the key's folder in the key's turn, and its workspace was shown in that turn as drawn before the key.
@MainActor
public struct OwedNewTabPages {
    public let pages: [AgentPaneView]

    public init(in root: NSView) {
        var found: [AgentPaneView] = []
        // A view not laid out yet has no viewport to clip by.
        let clips = !root.bounds.isEmpty
        func visit(_ view: NSView) {
            for child in view.subviews where !child.isHidden {
                if let pending = (child as? any RevealPendingHosting)?.pendingRevealView as? AgentPaneView, pending.owesNewTabFrame {
                    found.append(pending)
                }
                guard let page = child as? AgentPaneView else { visit(child); continue }
                if page.owesNewTabFrame, !clips || child.convert(child.bounds, to: root).intersects(root.bounds) { found.append(page) }
            }
        }
        visit(root)
        pages = found
    }

    /// Whether a workspace's view `root` waits for such pages before its window shows it: only the view of a create in
    /// flight (`create`: its workspace is still the create's stand-in, as the made-ahead one a New Workspace key shows).
    /// A workspace the window lists already (a switch, the one a close reveals) is judged by its first frame alone.
    public static func awaits(in root: NSView, create: Bool) -> Bool {
        create && !OwedNewTabPages(in: root).pages.isEmpty
    }

    /// The first-frame wait of a workspace's view `root` (`firstFrame`, which takes the block that ends it): with
    /// ``awaits(in:create:)``, it also waits for those pages to draw (``whenDrawn(_:)``). The hold of the container that
    /// waits (``PaintHoldHosting``) keeps `root` clear, so the pages draw out of sight for it (``drawUnseen(while:)``).
    /// The window keeps the workspace before it until then, within the hold's own limit.
    public static func whenReady(in root: NSView, create: Bool, _ firstFrame: (@escaping () -> Void) -> Void, _ body: @escaping () -> Void) {
        guard awaits(in: root, create: create) else { return firstFrame(body) }
        let owed = OwedNewTabPages(in: root)
        if let hold = sequence(first: root, next: \.superview).dropFirst().lazy.compactMap({ ($0 as? any PaintHoldHosting)?.paintHold }).first {
            owed.drawUnseen(while: hold)
        }
        var left = 2
        let one = {
            left -= 1
            if left == 0 { body() }
        }
        firstFrame(one)
        owed.whenDrawn(one)
    }

    /// Runs `body` once every page paid its debt and then drew at the size it shows at, in its pane
    /// (``AgentPaneView/whenDrawnAtItsSize(_:)``: a moved page once it shows in place). Now with none.
    public func whenDrawn(_ body: @escaping () -> Void) {
        var left = pages.count
        guard left > 0 else { return body() }
        for page in pages {
            page.whenNewTabFramePaid { [weak page] in
                let one = {
                    left -= 1
                    if left == 0 { body() }
                }
                guard let page else { return one() }
                page.whenDrawnAtItsSize(one)
            }
        }
    }

    /// While `hold` keeps the view before `root` on screen, `root` is clear, and a Chromium page in place under a clear
    /// view is told hidden and draws no frame: the frame owed could come only at its limit. Each page draws out of
    /// sight instead (``AgentPaneView/drawUnseenForPaintHold()``) and comes back in place in the transaction that ends
    /// the hold, whichever way it ends. Nothing when no hold keeps a view.
    public func drawUnseen(while hold: PanePaintHold) {
        guard let kept = hold.kept else { return }
        // Each page shows what it drew when the hold ends before its frame (its limit under load), as a page the daemon's
        // pane took over does: the screen before, not its stand-in pane's bare ground until its debt is paid.
        pages.forEach { $0.keepsDrawnFrameWhileOwing() }
        let unseen = pages.filter { $0.drawUnseenForPaintHold() }
        guard !unseen.isEmpty else { return }
        let back = { for page in unseen { page.endDrawingUnseen() } }
        if !hold.afterHold(of: kept, back) { back() }
    }
}
