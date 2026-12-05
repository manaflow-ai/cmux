public import AppKit
public import CmuxNextDesign
import CmuxNextPages
import QuartzCore

/// The picture that a cold New Tab key lays over its pane (``AgentPaneNewTabFrame/cover(_:area:appearance:ending:clearing:)``),
/// with each view that it cleared under it and the alpha that view had. It takes no clicks.
private final class NewTabKeyCover: NSView {
    struct Cleared {
        weak var view: NSView?
        let alpha: CGFloat
    }

    var cleared: [Cleared] = []

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

extension AgentPaneNewTabFrame {
    /// Where a New Tab page shows in `host` (a pane's content area, in `pane`), in the host's coordinates: the area
    /// under the strip (`strip` high, on the pane's top when `stripOnTop`). A New Tab page shows its omnibar, so it never
    /// shares the tab row. The host is the whole pane while it shows content that shares the row (a chat's tools) or a
    /// browser's band; the page's area is then the host's part that the strip leaves. Else it is the host's bounds.
    public static func pageArea(of host: NSView, in pane: NSView, strip: CGFloat, stripOnTop: Bool) -> NSRect {
        let shown = pane.convert(host.bounds, from: host)
        guard strip > 0, shown.height > pane.bounds.height - strip + 0.5 else { return host.bounds }
        let y = stripOnTop == pane.isFlipped ? pane.bounds.minY + strip : pane.bounds.minY
        return host.convert(NSRect(x: shown.minX, y: y, width: shown.width, height: pane.bounds.height - strip), from: pane)
    }

    /// A cold New Tab key (no page view until the next frame, `NewTabPage.open`): lays the New Tab picture at `area`
    /// (``pageArea(of:in:strip:stripOnTop:)``) over `host`, in the key's turn, with the new tab's cell, so the pane never
    /// shows the tab before with the new cell. Nothing without a picture for that size and look.
    ///
    /// The picture keeps its page's clear areas (``capture(_:in:)``), and the tab before must not show through them. So
    /// each view in `clearing` that `host` shows (the pane's content, its launch picture) draws nothing (alpha 0, a
    /// Chromium page's window hidden with it) until ``uncover(_:keepingPicture:)``. `hold` (the pane's paint hold) ends
    /// first: the view it keeps goes and the one it waits for shows, so no hold shows a view under the picture later. A
    /// second key takes the first one's picture away first, with what it cleared.
    public func cover(_ host: PaneContentAreaView, area: NSRect, appearance: NSAppearance.Name?, ending hold: PanePaintHold, clearing views: [NSView?]) {
        Self.uncover(host)
        guard !area.isEmpty, let image = image(size: area.size, appearance: appearance) else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        hold.end()
        let cover = NewTabKeyCover(frame: area)
        cover.wantsLayer = true
        // The area's edge away from the strip holds it: a host that resizes keeps it at the page's place and size.
        cover.autoresizingMask = area == host.bounds ? [.width, .height] : [.width, area.minY <= host.bounds.minY ? .maxYMargin : .minYMargin]
        cover.layer?.contentsGravity = .topLeft
        cover.layer?.contentsScale = image.recommendedLayerContentsScale(host.window?.backingScaleFactor ?? 2)
        cover.layer?.contents = image.layerContents(forContentsScale: cover.layer?.contentsScale ?? 2)
        // Under the picture's clear areas, the ground the host paints under a New Tab page at rest. A host that paints
        // none now (a chat's tools share the tab row: the chat painted the only ground) would show the window's backdrop
        // there. A host that paints one shows it already: a second fill over a see-through ground would make the pane
        // more opaque than the page shows it. In a see-through window the resting ground is nil, as under the page.
        if (host.layer?.backgroundColor?.alpha ?? 0) == 0, !host.paneGroundIsOwnedAbove { cover.layer?.backgroundColor = host.restingGround }
        for case let view? in views where view.superview === host && !view.isHidden && view.alphaValue > 0 {
            cover.cleared.append(NewTabKeyCover.Cleared(view: view, alpha: view.alphaValue))
            view.alphaValue = 0
            PageWebView.syncChromiumVisibility(in: view)
        }
        host.addSubview(cover, positioned: .above, relativeTo: nil)
        host.keyCover = cover
    }

    /// Takes `host`'s New Tab key picture away, in one transaction: each view it cleared draws again with the alpha it
    /// had (one that something else gave an alpha meanwhile keeps that one). Its pane shows its selection
    /// (`showSelected`, in the transaction that shows the page or the tab shown instead), lets its content go (a close, a
    /// move), or takes a second key. Inside a caller's transaction, the change commits with the caller's.
    ///
    /// `keepingPicture`: the pane let the tab before go while its New Tab page has no view yet, and keeps the picture.
    /// Only the cleared views that no longer draw in `host` (hidden, parked away or out of it) get their alpha back now,
    /// so another pane that shows one draws it, and one whose page never comes does not stay clear for good; nothing of
    /// them shows through the picture. Each leaves the list: the full uncover later sets no alpha again.
    public static func uncover(_ host: PaneContentAreaView, keepingPicture: Bool = false) {
        guard let cover = host.keyCover else { return }
        let covered = cover as? NewTabKeyCover
        let givesBack = { (cleared: NewTabKeyCover.Cleared) in !keepingPicture || cleared.view.map { $0.superview !== host || $0.isHidden } ?? true }
        let given = covered?.cleared.filter(givesBack) ?? []
        if !keepingPicture { host.keyCover = nil }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for cleared in given {
            guard let view = cleared.view, view.alphaValue == 0 else { continue }
            view.alphaValue = cleared.alpha
            PageWebView.syncChromiumVisibility(in: view)
        }
        if keepingPicture { covered?.cleared.removeAll(where: givesBack) } else { cover.removeFromSuperview() }
        CATransaction.commit()
    }
}
