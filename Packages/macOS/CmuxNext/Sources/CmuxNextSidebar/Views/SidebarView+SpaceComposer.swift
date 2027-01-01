public import AppKit
import CmuxNextDesign
import QuartzCore

// The Create a Space page (Lucas 2026-12-07): a new space's name, icon, browser profile, theme and color, set
// up in the sidebar where its rows will show. It covers everything between the titlebar row and the footer: every
// view laid out there is cleared while it shows (``layoutSpaceComposer(bottom:)``).
/// The page's state on the sidebar: the page over the list, the views it cleared, a page on its way out, and the
/// previous space's snapshot sliding out beside an entering page.
struct SpaceComposerSlot {
    var page: NSView?
    var hidden: [NSView] = []
    var leaving: NSView?
    var outgoing: NSView?
    var creating = false
}

extension SidebarView {
    static let composerEnterKey = "spaceComposer.enter"
    static let composerExitKey = "spaceComposer.exit"
    static let composerOutgoingKey = "spaceComposer.outgoing"

    /// Snapshot and swipe release velocity captured before Create a Space opens, so the previous space's sidebar
    /// content slides out to the leading edge in lockstep as Create a Space slides in from trailing.
    public struct SpaceComposerTransition {
        let outgoing: CGImage?
        let scale: CGFloat
        let velocity: CGFloat
    }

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

    /// The previous space's sidebar snapshot sliding out while a new page slides in: the reveal and layout leave it alone.
    var outgoingComposer: NSView? {
        get { composer.outgoing }
        set { composer.outgoing = newValue }
    }

    /// The page shown over the list; nil gives the list back. The App owns the page and its actions.
    public var spaceComposer: NSView? {
        get { spaceComposerView }
        set {
            guard newValue !== spaceComposerView else { return }
            clearOutgoingComposer()
            spaceComposerView?.layer?.removeAnimation(forKey: Self.composerEnterKey)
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

    /// Captures the sidebar's outgoing content in the composer area and consumes any pull-to-create swipe velocity
    /// right before switching into the newly created space.
    public func prepareSpaceComposerTransition() -> SpaceComposerTransition {
        let velocity = spacePaging.takeCreateVelocity()
        spacePaging.slidesNextSwitch = false // the page slides in, not the list
        guard let window, Motion.sidebar.animatesMovement(in: window), !isHiddenOrHasHiddenAncestor else {
            return SpaceComposerTransition(outgoing: nil, scale: window?.backingScaleFactor ?? 2, velocity: velocity)
        }
        let scale = window.backingScaleFactor
        let area = NSRect(x: 0, y: titlebarHeight, width: bounds.width, height: max(0, footer.frame.minY - titlebarHeight))
        guard area.width >= 1, area.height >= 1 else {
            return SpaceComposerTransition(outgoing: nil, scale: scale, velocity: velocity)
        }
        let pageLayer = spacePaging.page.layer
        let presentationShift = spacePaging.shift(of: spacePaging.page)
        let savedTransform = pageLayer?.transform
        // Hide any in-flight composer overlays while capturing the sidebar's underlying content so a leaving page
        // (whose model sublayerTransform is 0 during its exit animation) is never baked into the outgoing snapshot.
        let overlays = [leavingComposer, outgoingComposer, spaceComposerView].compactMap { $0 }
        let savedHidden = overlays.map(\.isHidden)
        Motion.sidebar.transaction(nil) {
            for overlay in overlays { overlay.isHidden = true }
            if let pageLayer, presentationShift != 0 {
                pageLayer.transform = CATransform3DMakeTranslation(presentationShift, 0, 0)
            }
        }
        let full = SidebarSpacePaging.picture(of: self, in: window)
        Motion.sidebar.transaction(nil) {
            for (overlay, wasHidden) in zip(overlays, savedHidden) { overlay.isHidden = wasHidden }
            if let pageLayer, let savedTransform, presentationShift != 0 {
                pageLayer.transform = savedTransform
            }
        }
        guard let full else {
            return SpaceComposerTransition(outgoing: nil, scale: scale, velocity: velocity)
        }
        let topPx = max(0, min(full.height, Int((area.minY * scale).rounded())))
        let heightPx = min(full.height - topPx, Int((area.height * scale).rounded(.up)))
        let cropped = heightPx >= 1 ? full.cropping(to: CGRect(x: 0, y: topPx, width: full.width, height: heightPx)) : nil
        return SpaceComposerTransition(outgoing: cropped, scale: scale, velocity: velocity)
    }

    /// Shows the Create a Space page, sliding it in from the trailing edge while pushing the previous space's
    /// sidebar snapshot out to the leading edge on the switch glide. Reduced motion: shows the page at once.
    public func openSpaceComposer(_ page: NSView, transition: SpaceComposerTransition? = nil) {
        clearOutgoingComposer()
        clearLeavingComposer()
        spacePaging.endSwitchSlide()
        spacePaging.endPaging()
        spaceComposer = page
        layoutSubtreeIfNeeded()
        guard let window, Motion.sidebar.animatesMovement(in: window), page.bounds.width >= 1 else { return }
        page.wantsLayer = true
        page.clipsToBounds = true
        guard let layer = page.layer else { return }
        let distance = page.bounds.width
        let glide = SidebarSpacePaging.Glide(response: SidebarSpacePaging.switchResponse, velocity: transition?.velocity ?? 0)
        var outgoingView: NSView?
        if let image = transition?.outgoing {
            let view = SpaceComposerOutgoingView(frame: page.frame, image: image, scale: transition?.scale ?? window.backingScaleFactor)
            addSubview(view, positioned: .below, relativeTo: page)
            outgoingComposer = view
            outgoingView = view
        }
        CATransaction.begin()
        CommitCompletion.set { [weak self, weak outgoingView] in
            guard let outgoingView else { return }
            outgoingView.removeFromSuperview()
            if let self, self.outgoingComposer === outgoingView { self.outgoingComposer = nil }
        }
        // The page's own bounds clip its contents, so the slide never draws over the pane beside the sidebar.
        layer.masksToBounds = true
        layer.removeAnimation(forKey: Self.composerExitKey)
        layer.removeAnimation(forKey: Self.composerEnterKey)
        let enter = SidebarSpacePaging.glideAnimation(glide, "sublayerTransform.translation.x", from: distance, to: 0)
        layer.add(enter, forKey: Self.composerEnterKey)
        if let outgoingLayer = outgoingView?.layer {
            let out = SidebarSpacePaging.glideAnimation(glide, "sublayerTransform.translation.x", from: 0, to: -distance)
            out.fillMode = .forwards
            out.isRemovedOnCompletion = false
            outgoingLayer.add(out, forKey: Self.composerOutgoingKey)
        }
        CATransaction.commit()
    }

    /// Claims an in-flight space creation for this sidebar; returns false while one is already pending.
    public func claimPendingSpaceCreate() -> Bool {
        guard !composer.creating else { return false }
        composer.creating = true
        return true
    }

    /// Runs the space switch and opens Create a Space with a lockstep slide-in transition when `shouldPrepare` is
    /// true and `performSwitch()` enters the new space; otherwise settles any held pull-to-create band.
    public func finishSpaceComposerCreate(shouldPrepare: Bool, performSwitch: () -> Bool, makePage: () -> NSView?) {
        composer.creating = false
        let transition = (shouldPrepare && spaceComposerView == nil) ? prepareSpaceComposerTransition() : nil
        guard performSwitch(), spaceComposerView == nil else {
            cancelPendingSpaceCreate()
            return
        }
        if let page = makePage() {
            openSpaceComposer(page, transition: transition)
        }
    }

    /// Releases a held pull-to-create band if creating or switching into the new space did not proceed.
    public func cancelPendingSpaceCreate() {
        composer.creating = false
        spacePaging.settleCreate()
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
        clearOutgoingComposer()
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
            if let self, self.leavingComposer === page {
                self.leavingComposer = nil
                self.spacePaging.slidesNextSwitch = false // no space to go back to: a later switch is not this slide's
            }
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
            spacePaging.slidesNextSwitch = true
            // The page's own bounds clip its contents, so the slide never draws over the pane beside the sidebar.
            page.clipsToBounds = true
            layer.masksToBounds = true
            let start = (layer.presentation() ?? layer).sublayerTransform.m41
            layer.removeAnimation(forKey: Self.composerEnterKey)
            let distance = page.bounds.width
            let glide = SidebarSpacePaging.glideAnimation(.init(response: SidebarSpacePaging.switchResponse),
                                                          "sublayerTransform.translation.x", from: start, to: distance)
            glide.fillMode = .forwards
            glide.isRemovedOnCompletion = false
            layer.add(glide, forKey: Self.composerExitKey)
        case .cancelled:
            layer.removeAnimation(forKey: Self.composerEnterKey)
            Motion.sidebar.set(layer, "opacity", to: Float(0), fade: .fadeOut, from: Float(1))
        }
        CATransaction.commit()
    }

    private func clearOutgoingComposer() {
        guard let outgoing = outgoingComposer else { return }
        outgoingComposer = nil
        outgoing.layer?.removeAllAnimations()
        outgoing.removeFromSuperview()
    }

    private func clearLeavingComposer() {
        guard let leaving = leavingComposer else { return }
        leavingComposer = nil
        leaving.layer?.removeAllAnimations()
        leaving.removeFromSuperview()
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
        if let outgoing = outgoingComposer {
            outgoing.frame = page.frame
            if outgoing.superview === self,
               let pageIndex = subviews.firstIndex(where: { $0 === page }),
               let outIndex = subviews.firstIndex(where: { $0 === outgoing }),
               outIndex != pageIndex - 1 {
                addSubview(outgoing, positioned: .below, relativeTo: page)
            }
        }
        let area = page.frame.insetBy(dx: 0, dy: 1)
        for view in subviews where view !== page && view !== outgoingComposer && view !== leavingComposer && view.frame.intersects(area) {
            view.alphaValue = 0
            if !composerHidden.contains(where: { $0 === view }) { composerHidden.append(view) }
        }
    }
}

/// Snapshot of the sidebar content sliding out behind an entering Create a Space page; never hit.
private final class SpaceComposerOutgoingView: NSView {
    private let imageLayer = CALayer()
    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    init(frame: NSRect, image: CGImage, scale: CGFloat) {
        super.init(frame: frame)
        wantsLayer = true
        clipsToBounds = true
        layer?.masksToBounds = true
        let safeScale = max(scale, 1)
        let naturalSize = NSSize(width: CGFloat(image.width) / safeScale, height: CGFloat(image.height) / safeScale)
        Motion.sidebar.transaction(nil) {
            imageLayer.contents = image
            imageLayer.contentsGravity = .resize
            imageLayer.contentsScale = safeScale
            imageLayer.frame = NSRect(origin: .zero, size: naturalSize)
            layer?.addSublayer(imageLayer)
        }
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
}
