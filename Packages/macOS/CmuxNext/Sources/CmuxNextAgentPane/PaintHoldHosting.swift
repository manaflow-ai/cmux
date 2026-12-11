public import AppKit
public import CmuxNextDesign

/// The pages that drew before in `root`'s shown part: not in a hidden tab or pane, not in a column
/// scrolled out of the viewport.
@MainActor
public struct DrawnPages {
    public let pages: [any WorkspacePageRedrawing]

    public init(in root: NSView) {
        var found: [any WorkspacePageRedrawing] = []
        let clips = !root.bounds.isEmpty
        func visit(_ view: NSView) {
            for child in view.subviews where !child.isHidden {
                if let pending = (child as? any RevealPendingHosting)?.pendingRevealView,
                   let page = pending as? any WorkspacePageRedrawing, page.hasDrawnFrame || page.needsRevealRedraw { found.append(page) }
                guard let page = child as? any WorkspacePageRedrawing else { visit(child); continue }
                if page.hasDrawnFrame || page.needsRevealRedraw, !clips || child.convert(child.bounds, to: root).intersects(root.bounds) { found.append(page) }
            }
        }
        visit(root)
        pages = found
    }

    /// Runs `body` once every page drew at the size it shows at after the next layout (now with none).
    /// Ask before the layout that resizes them: a page notes its new size as it lays out.
    public func whenRedrawn(_ body: @escaping () -> Void) {
        var left = pages.count
        guard left > 0 else { return body() }
        for page in pages {
            page.whenRedrawn {
                left -= 1
                if left == 0 { body() }
            }
        }
    }

    /// The layout ``whenRedrawn(_:)`` was asked before is done.
    public func layoutDone() {
        for page in pages { page.revealLayoutDone() }
    }
}

extension NSView {
    /// Neither it nor an ancestor is fully transparent. A view a hold keeps unseen (``PanePaintHold``, on it or on
    /// its whole workspace) shows in one frame when the hold ends, so nothing it starts then is seen half done.
    public var isOpaqueUpToItsWindow: Bool {
        sequence(first: self, next: \.superview).allSatisfy { $0.alphaValue > 0 }
    }
}

extension AgentPaneView {
    /// Its page drew no frame yet (``PaneFirstPaintGated/neverPainted``), or none since it left its window
    /// (``AgentPageRedraw/lostItsFrame``); a redraw at a new size is not this.
    public var neverPainted: Bool { !model.hasPainted && !(model.newTab != nil && model.hasBootPainted) || redraw.lostItsFrame }
    /// A hold's short limit passed before it painted: its pane draws its picture under it (``drawsLastPage``), true when
    /// one shows. False for a chat with none (a brand-new one): the hold keeps what it showed for it.
    public func standInUntilPainted() -> Bool {
        model.hasPainted || (model.newTab != nil && model.hasBootPainted) || drawsLastPage?() == true
    }
}

/// A container whose ``PanePaintHold`` may keep a view it swapped out on screen until the incoming view paints (the
/// window's content area).
@MainActor
public protocol PaintHoldHosting: AnyObject {
    var paintHold: PanePaintHold { get }
}

extension NSView {
    /// Defers `body` while a container's hold keeps this view on screen: it runs when the hold ends, in that frame.
    /// The view is going for good (a teardown asks): that hold still waits for its incoming view's first draw
    /// (``PanePaintHold/keptLeaves(_:)``). False when no hold keeps it (run it now).
    public func deferredPastPaintHold(_ body: @escaping () -> Void) -> Bool {
        let holds = sequence(first: self, next: { $0.superview }).dropFirst().lazy.compactMap { ($0 as? PaintHoldHosting)?.paintHold }
        return holds.contains { hold in
            guard hold.afterHold(of: self, body) else { return false }
            hold.keptLeaves(self)
            return true
        }
    }
}
