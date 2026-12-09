public import AppKit
import CmuxNextDesign

/// The pages in `root`'s shown part that have drawn no frame yet: a new or cold workspace's New Tab page or chat.
/// Shown as they are, they are clear (a New Tab page hides its cover) or their loading cover, not the workspace's
/// content. A page its pane already keeps unseen (its own hold, alpha 0) is not counted: the pane shows what it kept.
@MainActor
public struct UnpaintedPages {
    public let pages: [any PaneFirstPaintGated]

    public init(in root: NSView) {
        var found: [any PaneFirstPaintGated] = []
        // A view not laid out yet (a workspace built in this turn) has no viewport to clip by.
        let clips = !root.bounds.isEmpty
        func visit(_ view: NSView) {
            for child in view.subviews where !child.isHidden && child.alphaValue > 0 {
                if let pending = (child as? any RevealPendingHosting)?.pendingRevealView,
                   let page = pending as? any PaneFirstPaintGated, page.neverPainted {
                    found.append(page)
                }
                guard let page = child as? any PaneFirstPaintGated else {
                    visit(child)
                    continue
                }
                if page.neverPainted, !clips || child.convert(child.bounds, to: root).intersects(root.bounds) { found.append(page) }
            }
        }
        visit(root)
        pages = found
    }

    /// Runs `body` once every page painted its first frame (now with none).
    public func whenPainted(_ body: @escaping () -> Void) {
        var left = pages.count
        guard left > 0 else { return body() }
        for page in pages {
            page.whenFirstPainted {
                left -= 1
                if left == 0 { body() }
            }
        }
    }
}

/// A pane's content view that can wait for the view of its selected tab: a pane of a workspace not shown since launch
/// has a selected tab and no view for it yet, because that view is made on a later frame (one new page or surface a
/// frame). Until then the pane shows its tab row over an empty content area.
@MainActor
public protocol PaneFirstShowPending: NSView {
    /// The pane has a selected tab and has shown no view for it yet.
    var awaitsFirstShow: Bool { get }
    /// Runs `body` once the pane shows a view: now when it waits for none.
    func whenFirstShown(_ body: @escaping () -> Void)
}

/// The panes in `root`'s shown part that wait for the view of their selected tab (``PaneFirstShowPending``).
/// A window that shows such a workspace as it is shows empty panes under their tab rows: no page is in the view tree
/// yet, so ``UnpaintedPages`` finds nothing to wait for. O(the views above the panes).
@MainActor
public struct UnshownPanes {
    public let panes: [any PaneFirstShowPending]

    public init(in root: NSView) {
        var found: [any PaneFirstShowPending] = []
        // Neither a root nor a pane not laid out yet (a workspace built in this turn) has a place to clip by.
        let clips = !root.bounds.isEmpty
        func visit(_ view: NSView) {
            for child in view.subviews where !child.isHidden && child.alphaValue > 0 {
                guard let pane = child as? any PaneFirstShowPending else {
                    visit(child)
                    continue
                }
                if pane.awaitsFirstShow, !clips || child.bounds.isEmpty || child.convert(child.bounds, to: root).intersects(root.bounds) { found.append(pane) }
            }
        }
        visit(root)
        panes = found
    }

    /// Runs `body` once every pane showed a view (now with none), and `each` with each pane as it does.
    public func whenShown(each: @escaping (NSView) -> Void = { _ in }, _ body: @escaping () -> Void) {
        var left = panes.count
        guard left > 0 else { return body() }
        for pane in panes {
            pane.whenFirstShown { [weak pane] in
                if let pane { each(pane) }
                left -= 1
                if left == 0 { body() }
            }
        }
    }
}

/// What a workspace's first frame waits for when the window shows it in place of another: its shown panes that have
/// no view for their selected tab yet (``UnshownPanes``), its shown pages that never painted (``UnpaintedPages``), and,
/// `resized` (shown again at another size than it was parked at), its chats drawn at the new size (``DrawnPages``).
/// A tab switch in a pane waits for the same pages (``PanePaintHold``).
@MainActor
public struct WorkspaceFirstFrame {
    private let root: NSView

    public init(of root: NSView) {
        self.root = root
    }

    /// Whether any visible child surface (including views deferred by `WindowEntryHandoff`) has a
    /// size/scale mismatch, needs a reveal redraw (e.g. purged volatile IOSurface), or awaits paint.
    public func hasChildMismatchOrPendingReveal(targetSize: CGSize?) -> Bool {
        var found = false
        let clips = !root.bounds.isEmpty
        func visit(_ view: NSView) {
            guard !found else { return }
            for child in view.subviews where !child.isHidden && child.alphaValue > 0 {
                if let host = child as? any RevealPendingHosting {
                    let expected = host.expectedContentSizeForReveal ?? targetSize
                    if let pending = host.pendingRevealView {
                        if let expected, expected.width >= 1, expected.height >= 1,
                           abs(pending.frame.width - expected.width) > 1 || abs(pending.frame.height - expected.height) > 1 {
                            found = true; return
                        }
                        if (pending as? any WorkspacePageRedrawing)?.needsRevealRedraw == true
                            || (pending as? any PaneFirstPaintGated)?.awaitsFirstPaint == true {
                            found = true; return
                        }
                    } else if let expected, expected.width >= 1, expected.height >= 1 {
                        func hasSizedChildMismatch(_ container: NSView) -> Bool {
                            for sub in container.subviews where !sub.isHidden && sub.alphaValue > 0 {
                                if sub is any PaneFirstPaintGated {
                                    if abs(sub.frame.width - expected.width) > 1 || abs(sub.frame.height - expected.height) > 1 {
                                        return true
                                    }
                                    continue
                                }
                                if sub is any WorkspacePageRedrawing,
                                   abs(sub.frame.width - expected.width) > 1 || abs(sub.frame.height - expected.height) > 1 {
                                    return true
                                }
                                if hasSizedChildMismatch(sub) { return true }
                            }
                            return false
                        }
                        if hasSizedChildMismatch(child) { found = true; return }
                    }
                }
                if let redrawable = child as? any WorkspacePageRedrawing, redrawable.needsRevealRedraw,
                   !clips || child.convert(child.bounds, to: root).intersects(root.bounds) {
                    found = true
                    return
                }
                visit(child)
            }
        }
        visit(root)
        return found
    }

    /// Whether the window keeps the outgoing workspace until ``whenReady(_:)`` answers. `prerendered`: the view was laid
    /// out and drawn off screen in the window before it was asked for (Cmd-N's reserved view, its settled design); it
    /// shows at once, in the key's frame.
    public func awaits(resized: Bool, prerendered: Bool = false) -> Bool {
        guard !prerendered else { return false }
        return !UnshownPanes(in: root).panes.isEmpty || !UnpaintedPages(in: root).pages.isEmpty || resized && !DrawnPages(in: root).pages.isEmpty
    }

    /// Runs `body` once every unpainted page painted and every drawn one drew at the size it shows at.
    ///
    /// Lays `root` out now only for pages that drew before (chats, terminals): they note their new size as they lay out. Pages that never
    /// painted paint after the window's own layout pass (`WindowRootView.show` sized the workspace, which marks it), so
    /// a workspace replaced before that pass (the next of fifty quick Cmd-Ns hands its hold off) is never laid out, and
    /// a burst of presses costs what one does (cmux#44329). It is not marked again here: a hidden view keeps the mark,
    /// and every later pass of the window walked each hidden workspace so marked.
    ///
    /// A pane with no view for its selected tab yet has no page to wait for: its show makes one, so once every such
    /// pane showed, the pages unpainted then are waited for like the ones here now. A pane that never shows a view
    /// answers nothing: the hold that asked ends at its own limit, as for a page that never paints.
    ///
    /// Such a page is made while a hold keeps `root` unseen. In place under a clear view a Chromium page is told
    /// hidden and draws no frame, so the frame waited for could not come: from its pane's first show the page draws
    /// out of sight for that hold (``PanePaintHold/drawUnseen(_:)``), and the hold's end puts it back.
    public func whenReady(_ body: @escaping () -> Void) {
        let unshown = UnshownPanes(in: root)
        var left = unshown.panes.isEmpty ? 2 : 3
        let one = {
            left -= 1
            if left == 0 { body() }
        }
        let drawn = DrawnPages(in: root)
        if !unshown.panes.isEmpty {
            let hold = root.paintHoldKeepingItUnseen
            unshown.whenShown(each: { [weak hold] pane in
                for page in UnpaintedPages(in: pane).pages { if let page = page as? any PanePaintHoldUnseen { hold?.drawUnseen(page) } }
            }, { [weak root] in if let root { UnpaintedPages(in: root).whenPainted(one) } })
        }
        UnpaintedPages(in: root).whenPainted(one)
        drawn.whenRedrawn(one)
        guard !drawn.pages.isEmpty else { return }
        root.layoutSubtreeIfNeeded()
        drawn.layoutDone() // a terminal whose size went with that layout waits for its frame; one at its size answers
    }
}
