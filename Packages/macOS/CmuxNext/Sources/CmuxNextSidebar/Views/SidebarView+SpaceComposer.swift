public import AppKit
import CmuxNextDesign
import QuartzCore

// The Create a Space page (Lucas 2026-12-07): a new space's name, icon, browser profile, theme and color, set
// up in the sidebar where its rows will show. It covers everything between the titlebar row and the footer: every
// view laid out there is cleared while it shows (``layoutSpaceComposer(bottom:)``).
/// The page's state on the sidebar: the page over the list, the views it cleared, and a page on its way out.
struct SpaceComposerSlot {
    var page: NSView?
    var hidden: [NSView] = []
    var leaving: NSView?
}

extension SidebarView {
    /// The Create a Space page over the list (`spaceComposer`); nil shows the list. While it shows, no update,
    /// notice or Now Playing card takes the slot over its buttons (`layout`).
    var spaceComposerView: NSView? {
        get { composer.page }
        set { composer.page = newValue }
    }

    /// The views the page cleared, given back when it goes.
    var composerHidden: [NSView] {
        get { composer.hidden }
        set { composer.hidden = newValue }
    }

    /// A page on its way out (``closeSpaceComposer(_:completion:)``): the reveal leaves it alone.
    var leavingComposer: NSView? {
        get { composer.leaving }
        set { composer.leaving = newValue }
    }

    /// The page shown over the list; nil gives the list back. The App owns the page and its actions.
    public var spaceComposer: NSView? {
        get { spaceComposerView }
        set {
            guard newValue !== spaceComposerView else { return }
            spaceComposerView?.removeFromSuperview()
            spaceComposerView = newValue
            if let newValue {
                newValue.translatesAutoresizingMaskIntoConstraints = true
                addSubview(newValue)
            } else {
                _ = restoreComposerCovered()
            }
            needsLayout = true
        }
    }

    /// How the page leaves (Lucas 2026-12-07: "smoother and less jumpy").
    public enum SpaceComposerExit {
        /// The space was made and stays: the page fades out as the list fades in under it.
        case created
        /// The space goes and the window turns back to the space before it: the page slides away to the trailing
        /// side on the switch's glide, as the old space's page does, while the list slides in.
        case cancelled
    }

    /// Takes the page away with motion, then runs `completion` once it is off screen (the App removes a cancelled
    /// space then, so the rows do not reload under the slide). Reduced motion: the page goes at once.
    public func closeSpaceComposer(_ exit: SpaceComposerExit, completion: (() -> Void)? = nil) {
        guard let page = spaceComposerView else {
            completion?()
            return
        }
        guard let window, Motion.sidebar.animatesMovement(in: window) || Motion.sidebar.animatesFades else {
            spaceComposer = nil
            completion?()
            return
        }
        // The page leaves the composer's slot now (a new page could open while this one is still going), and the
        // list's pieces take their alpha back from the layout before they fade or slide in.
        spaceComposerView = nil
        leavingComposer = page
        let restored = restoreComposerCovered()
        page.wantsLayer = true
        guard let layer = page.layer else {
            leavingComposer = nil
            page.removeFromSuperview()
            completion?()
            return
        }
        CATransaction.begin()
        CommitCompletion.set { [weak self, weak page] in
            page?.removeFromSuperview()
            if let self, self.leavingComposer === page { self.leavingComposer = nil }
            completion?()
        }
        switch exit {
        case .created:
            for view in restored {
                guard let listLayer = view.layer else { continue }
                Motion.sidebar.set(listLayer, "opacity", to: Float(view.alphaValue), fade: .fadeIn, from: Float(0))
            }
            Motion.sidebar.set(layer, "opacity", to: Float(0), fade: .fadeOut, from: Float(1))
        case .cancelled where Motion.sidebar.animatesMovement(in: window):
            // The page's own bounds clip its contents, so the slide never draws over the pane beside the sidebar.
            layer.masksToBounds = true
            let distance = page.bounds.width
            let glide = SidebarSpacePaging.glideAnimation(.init(response: SidebarSpacePaging.switchResponse),
                                                          "sublayerTransform.translation.x", from: 0, to: distance)
            glide.fillMode = .forwards
            glide.isRemovedOnCompletion = false
            layer.add(glide, forKey: "spaceComposer.exit")
        case .cancelled:
            Motion.sidebar.set(layer, "opacity", to: Float(0), fade: .fadeOut, from: Float(1))
        }
        CATransaction.commit()
    }

    /// Gives the cleared views back once the page left its slot: the hover chrome (the bands, the strip, the cards
    /// and tray Minimal Mode fades) takes the reveal's alpha again from 0, on the reveal's own fade, so a band the
    /// mode hides stays hidden; every other view (the list) takes full alpha at once. Returns those, for a caller's
    /// own fade in.
    private func restoreComposerCovered() -> [NSView] {
        let covered = composerHidden
        composerHidden.removeAll()
        let revealed = Set(([aboveFade, belowFade, profileBar] + minimalChromeViews).map(ObjectIdentifier.init))
        let plain = covered.filter { !revealed.contains(ObjectIdentifier($0)) }
        for view in plain { view.alphaValue = 1 }
        reapplyChromeReveal()
        needsLayout = true
        layoutSubtreeIfNeeded()
        return plain
    }

    /// Whether the page clears `view` now: the reveal leaves it alone until the page goes.
    func composerCovers(_ view: NSView) -> Bool {
        spaceComposerView != nil && composerHidden.contains { $0 === view }
    }

    /// Runs at the end of `layout`, after the reveal set its alphas: the page from the titlebar row's bottom down to
    /// the footer, and every other view laid out under it cleared (the list's fades, the bands, the Priority view,
    /// the strip at the top, the needs-you tray, the header art). Cleared (alpha 0), never hidden: the sidebar's
    /// background is often translucent and the page has no fill, and the space switch that opens the page slides
    /// the list and pins the Chief rows in `edgeFade`; that slide, its cleanup and the rows' layout must run as usual
    /// under the page. Hidden, they left the Chief row at a stale height under the new space's workspace (Lucas
    /// 2026-12-07).
    func layoutSpaceComposer(bottom: CGFloat) {
        guard let page = spaceComposerView else { return }
        let top = titlebarHeight
        page.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bottom - top))
        if page.superview === self, subviews.last !== page { addSubview(page, positioned: .above, relativeTo: nil) }
        let area = page.frame.insetBy(dx: 0, dy: 1)
        for view in subviews where view !== page && view.frame.intersects(area) {
            view.alphaValue = 0
            if !composerHidden.contains(where: { $0 === view }) { composerHidden.append(view) }
        }
    }
}
