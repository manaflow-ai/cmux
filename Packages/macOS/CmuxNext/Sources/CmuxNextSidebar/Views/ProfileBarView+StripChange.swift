import AppKit
import CmuxNextDesign

/// What the strip showed: its spaces in order and their slots, the "+" last.
struct ShownStrip {
    var profiles: [SidebarProfile]
    var rects: [NSRect]
}

// A new or removed space re-centers the strip by half a slot. The marks are one picture, so a crossfade of the old
// and new pictures showed every dot twice, the new dot popped in and the "+" jumped (Lucas 2026-12-05: "animate the
// bottom dots more carefully"). Each dot moves on its own instead (`StripChange`).
extension ProfileBarView {
    /// Moves the dots from `shown` to the strip the model has now.
    func animateStripChange(from shown: ShownStrip) {
        let running = stripChange
        endStripChange()
        guard let change = StripChange.start(on: self, from: shown, handingOver: running) else { return }
        marks.isHidden = true
        stripChange = change
    }

    /// The current space changed while the dots move: they take the new look, crossfading.
    func restyleStripChange() {
        stripChange?.restyle(on: self)
    }

    /// The moving dots go: the bar draws its marks again.
    func endStripChange() {
        guard let change = stripChange else { return }
        stripChange = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change.container.removeFromSuperlayer()
        marks.isHidden = dotDrag != nil
        CATransaction.commit()
        marks.needsDisplay = true
    }
}

/// The dots as layers of their own while a new or removed space moves them, on the rows' switch spring: a new
/// space's dot grows in where the "+" was, a removed one fades where it was, and the "+" slides to its new slot.
@MainActor final class StripChange {
    /// The scale a dot enters from and leaves to (never from nothing).
    static let entryScale: CGFloat = 0.9
    private static let moveKey = "strip.move"

    let container: CALayer
    private(set) var dots: [ProfileKey: CALayer] = [:]
    let plus = CALayer()

    private init(container: CALayer) {
        self.container = container
    }

    /// The dots of `bar` moving from `shown` to the strip its model has now, over the bar's marks; nil when nothing
    /// moves (a dot drag, reduced motion, a scrolled strip). A change still `running` hands over from where its
    /// layers show.
    static func start(on bar: ProfileBarView, from shown: ShownStrip, handingOver running: StripChange?) -> StripChange? {
        var live: [ProfileKey: CGFloat] = [:]
        if let running { for (id, dot) in running.dots { live[id] = shownX(of: dot) } }
        let rects = bar.slotRects(), strip = bar.strip, model = bar.model
        guard bar.dotDrag == nil, let host = bar.layer, let window = bar.window, Motion.sidebar.animatesMovement(in: window),
              !strip.scrolled, rects.count == model.profiles.count + 1,
              let oldPlus = running.map({ shownX(of: $0.plus) }) ?? shown.rects.last?.midX else { return nil }
        let scale = window.backingScaleFactor
        let glide = SidebarSpacePaging.Glide(response: SidebarSpacePaging.switchResponse)
        let change = StripChange(container: CALayer())
        let oldIndex = Dictionary(shown.profiles.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CommitCompletion.set { [weak bar, weak change] in
            guard let bar, let change, bar.stripChange === change else { return }
            bar.endStripChange()
        }
        change.container.frame = bar.bounds
        for (offset, profile) in model.profiles.enumerated() {
            let slot = rects[offset]
            let dot = dotLayer(bar, profile, slot: slot, scale: scale, compact: strip.compact)
            change.container.addSublayer(dot)
            change.dots[profile.id] = dot
            if let x = live[profile.id] ?? oldIndex[profile.id].map({ shown.rects[$0].midX }) {
                move(dot, from: x, to: slot.midX, glide)
            } else {
                move(dot, from: oldPlus, to: slot.midX, glide)
                fade(dot, in: true, glide)
            }
        }
        let kept = Set(model.profiles.map(\.id))
        for (offset, profile) in shown.profiles.enumerated() where !kept.contains(profile.id) && shown.rects.indices.contains(offset) {
            var slot = shown.rects[offset]
            if let x = live[profile.id] { slot.origin.x = x - slot.width / 2 }
            let dot = dotLayer(bar, profile, slot: slot, scale: scale, compact: strip.compact, active: false)
            change.container.addSublayer(dot)
            fade(dot, in: false, glide)
        }
        let plusSlot = rects[model.profiles.count], plus = change.plus
        plus.contentsScale = scale
        plus.contents = bar.performWithTheme { ProfileBarView.render(plusSlot.size, scale: scale) { bar.drawPlus(in: $0) } }
        plus.frame = plusSlot
        change.container.addSublayer(plus)
        move(plus, from: oldPlus, to: plusSlot.midX, glide)
        host.addSublayer(change.container)
        CATransaction.commit()
        return change
    }

    /// The current space of `bar` changed while the dots move: they take the new look, crossfading.
    func restyle(on bar: ProfileBarView) {
        guard let window = bar.window else { return }
        let rects = bar.slotRects(), compact = bar.strip.compact
        for (offset, profile) in bar.model.profiles.enumerated() {
            guard let dot = dots[profile.id], rects.indices.contains(offset) else { continue }
            let old = dot.contents
            let active = profile.id == bar.model.activeProfileID
            guard let new = Self.dotImage(bar, profile, size: rects[offset].size, scale: window.backingScaleFactor,
                                          compact: compact && !active, active: active) else { continue }
            Motion.sidebar.set(dot, "contents", to: new, fade: .crossfade, from: old)
        }
    }

    /// One dot drawn on a layer of its own at `slot`, in the look of the current state (`active` overrides it).
    private static func dotLayer(_ bar: ProfileBarView, _ profile: SidebarProfile, slot: NSRect, scale: CGFloat, compact: Bool,
                                 active: Bool? = nil) -> CALayer {
        let isActive = active ?? (profile.id == bar.model.activeProfileID)
        let dot = CALayer()
        dot.contentsScale = scale
        dot.contents = dotImage(bar, profile, size: slot.size, scale: scale, compact: compact && !isActive, active: isActive)
        dot.frame = slot
        return dot
    }

    private static func dotImage(_ bar: ProfileBarView, _ profile: SidebarProfile, size: NSSize, scale: CGFloat, compact: Bool,
                                 active: Bool) -> CGImage? {
        bar.performWithTheme {
            ProfileBarView.render(size, scale: scale) { rect in
                bar.draw(profile: profile, in: rect, active: active, hovered: false, compact: compact)
                bar.drawWindowMark(for: profile, in: rect, compact: compact)
            }
        }
    }

    /// The x a layer shows now.
    private static func shownX(of layer: CALayer) -> CGFloat {
        (layer.presentation() ?? layer).position.x
    }

    /// Moves `layer` (its model already at `to`) from `from` on the glide.
    private static func move(_ layer: CALayer, from: CGFloat, to: CGFloat, _ glide: SidebarSpacePaging.Glide) {
        guard from != to else { return }
        layer.add(SidebarSpacePaging.glideAnimation(glide, "position.x", from: from, to: to), forKey: moveKey)
    }

    /// Grows `layer` in from `entryScale` and transparent, or shrinks it out to them.
    private static func fade(_ layer: CALayer, in entering: Bool, _ glide: SidebarSpacePaging.Glide) {
        let small = entryScale
        layer.opacity = entering ? 1 : 0
        layer.transform = entering ? CATransform3DIdentity : CATransform3DMakeScale(small, small, 1)
        layer.add(SidebarSpacePaging.glideAnimation(glide, "transform.scale", from: entering ? small : 1, to: entering ? 1 : small),
                  forKey: "strip.scale")
        Motion.sidebar.set(layer, "opacity", to: NSNumber(value: entering ? 1 : 0), fade: entering ? .fadeIn : .fadeOut,
                           from: NSNumber(value: entering ? 0 : 1))
    }
}
