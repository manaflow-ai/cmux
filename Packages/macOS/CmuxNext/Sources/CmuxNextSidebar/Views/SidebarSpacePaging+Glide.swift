import AppKit
import CmuxNextDesign
import OSLog
import QuartzCore

// The pages' glides: a release's spring, the hand-over of a turn to the live list, and the layer moves.
extension SidebarSpacePaging {
    /// A release's switch arrived mid-glide: the live list takes the new space's rows on the glide of the page beside
    /// (the same rows, the same place), and a picture of the old rows goes on with the glide the list had. Nothing on
    /// screen changes.
    func handOffTurn(_ beside: NSView) {
        pendingTarget = nil
        guard let window = host.window, let picture = Self.picture(of: page, in: window) else { return endPaging() }
        glideID += 1 // the release's completion is the turn's no more
        let id = glideID
        let outgoing = SpacePageView(frame: page.frame)
        outgoing.wantsLayer = true
        let image = CALayer()
        Motion.sidebar.transaction(nil) {
            image.contents = picture
            image.contentsGravity = .resize
            image.contentsScale = window.backingScaleFactor
            image.frame = outgoing.bounds
            outgoing.layer?.addSublayer(image)
        }
        (page.superview ?? host).addSubview(outgoing, positioned: .above, relativeTo: page)
        if let still { Self.clip(outgoing, below: still.cut) }
        turnOut?.removeFromSuperview()
        turnOut = outgoing
        CATransaction.begin()
        CommitCompletion.set { [weak self] in
            guard let self, self.liveHost != nil, self.glideID == id else { return }
            self.endPaging()
        }
        Self.mirror(page, to: outgoing)
        Self.mirror(beside, to: page)
        CATransaction.commit()
        if let view = neighbor?.view { retire(view) }
        neighbor = nil
        Self.log.debug("switch handed the glide to the live list")
    }

    /// Gives `to` the translation `from` has, its glide included (the glide's begin time is absolute, `translate`).
    static func mirror(_ from: NSView, to: NSView) {
        guard let source = from.layer, let layer = to.layer else { return }
        let keyPath = "transform.translation.x"
        let x = source.transform.m41
        layer.removeAnimation(forKey: translationKey)
        Motion.sidebar.transaction(nil) {
            (layer as? SpacePageLayer)?.shiftX = x
            layer.transform = CATransform3DMakeTranslation(x, 0, 0)
        }
        if let glide = source.animation(forKey: translationKey)?.copy() as? CAAnimation {
            layer.add(glide, forKey: translationKey)
        } else if x != 0 {
            layer.add(Motion.hold(keyPath, at: x), forKey: translationKey)
        }
    }
    func place(offset: CGFloat, animated spring: Glide?, completion: (() -> Void)? = nil) {
        CATransaction.begin()
        CATransaction.setCompletionBlock { MainActor.assumeIsolated { [weak self] in if self?.liveHost != nil { completion?() } } } // main-proof: CATransaction.h: the completion block is called on the main thread
        translate(page, -offset * width, animated: spring)
        if let neighbor, let current = pager?.index ?? profiles.firstIndex(where: { $0 == host.model.activeProfileID }) {
            let side: CGFloat = neighbor.index > current ? 1 : -1
            translate(neighbor.view, (side - offset) * width, animated: spring)
        }
        CATransaction.commit()
    }

    static let translationKey = "spacePaging.translation"

    /// Moves a page to `x`, with `spring` from its current on-screen offset.
    /// The spring holds its end value until the page moves
    /// again or goes away (cx-5k3r, "spaces animation is jank"): AppKit may
    /// reset a view-backed layer's model transform during a layout pass, so
    /// a finished settle would otherwise show the page back at 0 for the
    /// frames before its completion removes it (the old rows drawn over the
    /// new list). A move without a spring holds its value the same way
    /// (cx-gq1k): AppKit's geometry pass for a page just inserted at a
    /// swipe's first event reset its transform, so the next space's rows drew
    /// at 0 over the live list until the next event. At 0 nothing is held.
    func translate(_ view: NSView, _ x: CGFloat, animated spring: Glide?, from: CGFloat? = nil) {
        guard let layer = view.layer else { return }
        let keyPath = "transform.translation.x"
        let start = from ?? (layer.presentation() ?? layer).transform.m41
        layer.removeAnimation(forKey: Self.translationKey)
        Motion.sidebar.transaction(nil) {
            // A page's layer keeps its shift through AppKit's geometry writes.
            (layer as? SpacePageLayer)?.shiftX = x
            layer.transform = CATransform3DMakeTranslation(x, 0, 0)
        }
        guard let spring, Motion.sidebar.animatesMovement(in: view.window), start != x else {
            if x != 0 { layer.add(Motion.hold(keyPath, at: x), forKey: Self.translationKey) }
            return
        }
        let animation = Self.glideAnimation(spring, keyPath, from: start, to: x)
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) // absolute, so `mirror` can copy it mid-glide
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        layer.add(animation, forKey: Self.translationKey)
    }

    /// The `glide` spring from `from` to `to`, at the user's motion speed (the scale the sidebar's settle token
    /// gets), starting at the glide's velocity as far as it cannot pass `to`.
    static func glideAnimation(_ glide: Glide, _ keyPath: String, from: CGFloat, to: CGFloat) -> CASpringAnimation {
        let speed = Motion.sidebar.spring(.settle).response / MotionSpring.settle.base.response
        // motion: allow a glide carries the fingers' velocity and an absolute begin time a hand-off copies; Motion.set has neither. It keeps the user's motion speed (above) and `animatesMovement` (callers).
        let spring = SpringParameters(response: glide.response * speed, dampingFraction: 1) // motion: allow see above
        let animation = CASpringAnimation(keyPath: keyPath)
        animation.mass = 1
        animation.stiffness = spring.stiffness
        animation.damping = spring.damping
        animation.duration = spring.settlingTime(within: 0.002) // motion: allow the spring's own settling time
        animation.fromValue = from
        animation.toValue = to
        let distance = to - from
        if distance != 0 { animation.initialVelocity = spring.admitted(velocity: glide.velocity, distance: distance) / distance }
        return animation
    }

    /// Consumes the finger velocity recorded by a pull-to-create release.
    func takeCreateVelocity() -> CGFloat {
        defer { createVelocity = 0 }
        return createVelocity
    }

    /// Settles a held pull-to-create band back to rest when the create was refused or fell back without a switch.
    func settleCreate() {
        suppressNextSwitchSlide = false
        guard holdingCreate, pager == nil, pendingTarget == nil, slideOut == nil, turnOut == nil, neighbor == nil else { return }
        holdingCreate = false
        sentAt = nil
        createVelocity = 0
        guard Motion.sidebar.animatesMovement(in: host.window), shift(of: page) != 0 else { return endPaging() }
        glideID += 1
        let id = glideID
        let glide = Glide(response: Self.releaseResponse)
        gliding = true
        glideChip(offset: 0, fill: 0, from: shown, glide)
        place(offset: 0, animated: glide) { [weak self] in
            guard let self, self.glideID == id else { return }
            self.gliding = false
            guard self.slideOut == nil, self.pager == nil, self.neighbor == nil else { return }
            self.endPaging()
        }
    }
}
