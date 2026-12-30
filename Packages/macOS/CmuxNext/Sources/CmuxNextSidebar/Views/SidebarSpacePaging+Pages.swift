import AppKit
import CmuxNextDesign
import OSLog
import QuartzCore

// A switch that did not come from the fingers, and the pages themselves.
extension SidebarSpacePaging {
    // MARK: Switch slide

    /// A switch by dot, key, wheel, palette or CLI (not the fingers', whose page is already in place): takes a
    /// picture of the rows the list shows now, before the list shows the new space, and returns the slide to run
    /// after it, also with the strip hidden (`pagesSpaces`). Nil when nothing should move: a swipe's own switch, a
    /// space that is gone, reduced motion, or a list that is not on screen.
    func prepareSwitchSlide(leaving left: ProfileKey?, entering shown: ProfileKey?) -> (() -> Void)? {
        endSwitchSlide()
        if suppressNextSwitchSlide {
            suppressNextSwitchSlide = false
            return nil
        }
        guard pagesSpaces, pager == nil, pendingTarget == nil, let left, let shown, left != shown,
              let from = host.model.profiles.firstIndex(where: { $0.id == left }),
              let to = host.model.profiles.firstIndex(where: { $0.id == shown }),
              let window = host.window, Motion.sidebar.animatesMovement(in: window), !host.isHiddenOrHasHiddenAncestor,
              let picture = Self.picture(of: page, in: window) else { return nil }
        let side: CGFloat = to > from ? 1 : -1
        return { [weak self] in self?.runSwitchSlide(picture, side: side) }
    }

    /// The old rows' picture leaves to the side away from the new space while the live list comes in from that
    /// side, both at full opacity, on the switch glide (a page turn).
    func runSwitchSlide(_ picture: CGImage, side: CGFloat) {
        let container = SpacePageView(frame: page.frame)
        container.wantsLayer = true
        let image = CALayer()
        image.actions = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "contents": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull(),
        ]
        Motion.sidebar.transaction(nil) {
            image.contents = picture
            image.contentsGravity = .resize
            image.frame = container.bounds
            image.contentsScale = host.window?.backingScaleFactor ?? 2
            container.layer?.addSublayer(image)
        }
        (page.superview ?? host).addSubview(container, positioned: .above, relativeTo: page)
        slideOut = container
        host.clipsToBounds = true
        page.wantsLayer = true
        holdStill()
        if let still { Self.clip(container, below: still.cut) }
        CATransaction.begin()
        CommitCompletion.set { [weak self, weak container] in
            guard let self, self.liveHost != nil, let container, self.slideOut === container else { return }
            self.endSwitchSlide()
        }
        let glide = Glide(response: Self.switchResponse)
        translate(page, 0, animated: glide, from: side * width)
        translate(container, -side * width, animated: glide, from: 0)
        CATransaction.commit()
    }

    /// The slide ends, or stops where it is for a new switch or a swipe: the picture goes and the list is at rest.
    func endSwitchSlide() {
        guard let container = slideOut else { return }
        slideOut = nil
        container.layer?.removeAllAnimations()
        container.removeFromSuperview()
        releaseStill()
        translate(page, 0, animated: nil)
        if pager == nil, neighbor == nil { host.clipsToBounds = false }
    }

    /// The view's layers as drawn now, in the window's color space. `CALayer.render(in:)` draws in y-up space, so
    /// a flipped layer tree (the sidebar's) is drawn through a flip.
    private nonisolated static let fallbackSRGBSpace = CGColorSpace(name: CGColorSpace.sRGB)

    static func picture(of view: NSView, in window: NSWindow) -> CGImage? {
        guard let layer = view.layer, view.bounds.width >= 1, view.bounds.height >= 1 else { return nil }
        let size = view.bounds.size, scale = window.backingScaleFactor
        let space = window.colorSpace?.cgColorSpace ?? fallbackSRGBSpace
        guard let space, let context = CGContext(data: nil, width: Int((size.width * scale).rounded(.up)), height: Int((size.height * scale).rounded(.up)),
                                                 bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.scaleBy(x: scale, y: scale)
        if layer.isGeometryFlipped {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        layer.render(in: context)
        return context.makeImage()
    }

    // MARK: Pages

    /// A page of `sections` from their first row: it makes views for the rows in the page's
    /// frame only (`SidebarListView.pageViewport`), so a swipe costs the rows on screen, never
    /// every workspace of the space (space-switch-fast).
    func makePage(_ sections: [SidebarSection]) -> SpacePageView {
        let container = sparePage ?? SpacePageView(frame: page.frame)
        sparePage = nil
        let list = container.list ?? SidebarListView(model: SidebarModel())
        let model = list.model
        model.sections = sections
        model.collapsedSections = Set(sections.filter(\.isCollapsed).map(\.id)) // as `SidebarModel(sections:)` sets them
        (model.workspaceRow, model.rowBadgeStyle) = (host.model.workspaceRow, host.model.rowBadgeStyle)
        model.expanded = host.model.expanded
        model.detailedStatus = host.model.detailedStatus
        (model.showsTimestamps, model.relativeTimestamps) = (host.model.showsTimestamps, host.model.relativeTimestamps)
        model.settlesFinished = host.model.settlesFinished
        (model.showsColors, model.colorIndicator) = (host.model.showsColors, host.model.colorIndicator)
        model.showsLocalMachine = host.model.showsLocalMachine
        model.groupHeaderDetails = host.model.groupHeaderDetails
        model.activeWorkspaceID = host.model.activeWorkspaceID
        model.itemFavicon = host.model.itemFavicon // link rows draw the favicons the live list draws
        container.frame = page.frame
        container.wantsLayer = true
        container.layer?.masksToBounds = true
        list.frame = container.bounds
        list.pageViewport = container.bounds
        list.autoresizingMask = [.width]
        if list.superview !== container { container.addSubview(list) }
        container.list = list
        return container
    }

    /// A page leaves the screen and waits as the spare, at rest (no shift).
    func retire(_ view: NSView) {
        view.removeFromSuperview()
        guard let page = view as? SpacePageView else { return }
        if let layer = page.layer {
            layer.removeAllAnimations()
            Motion.sidebar.transaction(nil) {
                layer.mask = nil
                (layer as? SpacePageLayer)?.shiftX = 0
            }
        }
        sparePage = page
    }
}

/// A swipe's page: drawn only, never hit (the gesture and clicks stay on
/// the list).
final class SpacePageView: NSView {
    var list: SidebarListView?
    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func makeBackingLayer() -> CALayer { SpacePageLayer() }
}

/// A page's backing layer: it moves by `shiftX` only. AppKit writes a view's
/// geometry to its layer on the first display pass after the view is
/// inserted, transform included (identity), so a page placed at a swipe's
/// first event went back to 0 in the layer's value (cx-gq1k; the hold
/// animation only kept what the render server shows, and a host without a
/// screen shows nothing). Every transform written here is the page's shift.
nonisolated final class SpacePageLayer: CALayer {
    var shiftX: CGFloat = 0 {
        didSet { super.transform = CATransform3DMakeTranslation(shiftX, 0, 0) }
    }

    override init() { super.init() }

    override init(layer: Any) {
        super.init(layer: layer)
        shiftX = (layer as? SpacePageLayer)?.shiftX ?? 0
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    override var transform: CATransform3D {
        get { super.transform }
        set { super.transform = CATransform3DMakeTranslation(shiftX, 0, 0) }
    }

    override func setAffineTransform(_ transform: CGAffineTransform) {
        super.transform = CATransform3DMakeTranslation(shiftX, 0, 0)
    }
}
