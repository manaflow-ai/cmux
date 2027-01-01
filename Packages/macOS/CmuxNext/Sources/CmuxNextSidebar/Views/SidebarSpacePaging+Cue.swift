import AppKit
import CmuxNextDesign
import OSLog
import QuartzCore

// The "+" past the last space and the rows that stay still above the pages while they move.
extension SidebarSpacePaging {
    // MARK: Create cue

    /// The "+" past the last space for a pull of `pull` pages (0 hides it). Full at `createPull`.
    func showCreateCue(pull: CGFloat) {
        guard pull > 0 else { return hideCreateCue() }
        let cue = createCue ?? SpaceCreateCue()
        if createCue == nil, let superlayer = (page.superview ?? host).layer, let sidebar = host.layer {
            createCue = cue
            sidebar.insertSublayer(cue.glow, at: 0) // under everything the sidebar draws
            superlayer.addSublayer(cue.layer)
        }
        let container = page.superview ?? host
        let look = host.performWithTheme {
            SpaceCreateCue.Look(fill: Palette.selectionFill.cgColor, ink: Palette.textSecondary.cgColor, full: Palette.textPrimary.cgColor,
                                cutout: Palette.sidebarBackground.withAlphaComponent(1).cgColor, glow: Palette.textPrimary.cgColor)
        }
        cue.place(list: page.frame, flipped: container.isFlipped, edge: container.convert(page.frame, to: host), look: look)
        // The "+" filling to a full circle, and a pull back that empties it, each tap the trackpad (Lucas 2026-12-08):
        // the fingers feel the point where a release makes a space.
        if cue.show(fill: min(pull / Self.createPull, 1)) != nil {
            NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        }
    }

    /// One frame of the "+" going back with the band after a release: the pull the band shows on screen now.
    func settleCue() -> Bool {
        guard cueSettles, let cue = createCue else { return false }
        let band = max(0, -shift(of: page) / width)
        guard band * width >= 0.25 else {
            hideCreateCue()
            if let dots { PagingChip.move(dots, to: 0) }
            return false
        }
        let fill = SpacePager.unbanded(band) / Self.createPull
        cue.show(fill: fill)
        if let dots { PagingChip.move(dots, to: PagingChip.shift(dots, offset: 0, fill: min(fill, 1))) }
        return true
    }

    func hideCreateCue() {
        cueSettles = false
        createCue?.layer.removeFromSuperlayer()
        createCue?.glow.removeFromSuperlayer()
        createCue = nil
    }

    // MARK: Still rows

    /// Holds the rows every space shows still, as the list draws them now (`SpaceStillBand`). Nothing when the
    /// list is scrolled past them.
    func holdStill() {
        releaseStill()
        let list = host.list
        guard let window = host.window, let blocks = list.blocks,
              let band = SpaceStillBand(rows: list.displayed.rows, shared: { blocks.sections[$0].map(SpaceStillBand.isShared) ?? false })
        else { return }
        let cut = fromTop(list.convert(NSPoint(x: 0, y: band.cut), to: page))
        let next = band.next.map { fromTop(list.convert(NSPoint(x: 0, y: $0), to: page)) } ?? cut
        let scale = window.backingScaleFactor
        guard cut >= 1, let picture = Self.picture(of: page, in: window),
              let top = picture.cropping(to: CGRect(x: 0, y: 0, width: picture.width, height: min(picture.height, Int((cut * scale).rounded(.up)))))
        else { return }
        let size = page.bounds.size
        let rect = page.isFlipped ? CGRect(x: 0, y: 0, width: size.width, height: cut) : CGRect(x: 0, y: size.height - cut, width: size.width, height: cut)
        let view = SpacePageView(frame: page.convert(rect, to: page.superview ?? host))
        view.wantsLayer = true
        let image = CALayer()
        image.actions = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "contents": NSNull(), "onOrderIn": NSNull(), "onOrderOut": NSNull(),
        ]
        Motion.sidebar.transaction(nil) {
            image.contents = top
            image.contentsGravity = .resize
            image.contentsScale = scale
            image.frame = view.bounds
            view.layer?.addSublayer(image)
        }
        (page.superview ?? host).addSubview(view) // over the pages, the ones added later too (they go right above the list)
        Self.clip(page, below: cut)
        still = (view, cut, next, band.keys)
    }

    /// The still rows go: the list draws them again.
    func releaseStill() {
        guard let still else { return }
        self.still = nil
        still.view.removeFromSuperview()
        Motion.sidebar.transaction(nil) { page.layer?.mask = nil }
    }

    /// Points from `page`'s top to `point`, in its coordinates.
    func fromTop(_ point: NSPoint) -> CGFloat {
        page.isFlipped ? point.y : page.bounds.height - point.y
    }

    /// Hides what `view` draws above `cut` points from its top. The mask reaches far to both sides, so a page
    /// moved sideways stays clipped at the same height.
    static func clip(_ view: NSView, below cut: CGFloat) {
        guard let layer = view.layer else { return }
        let size = view.bounds.size, reach = max(size.width, 1) * 4, height = max(0, size.height - cut)
        let mask = CALayer()
        mask.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "backgroundColor": NSNull()]
        Motion.sidebar.transaction(nil) {
            mask.backgroundColor = CGColor(gray: 0, alpha: 1) // colour-allow: a mask uses only the alpha
            mask.frame = CGRect(x: -reach, y: view.isFlipped ? cut : 0, width: reach * 2 + size.width, height: height)
            layer.mask = mask
        }
    }
}
