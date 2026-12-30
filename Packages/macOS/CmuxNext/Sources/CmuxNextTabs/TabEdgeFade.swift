import AppKit
import CmuxNextCompat
import CmuxNextDesign
import QuartzCore

/// The strip's edge fades: a gradient mask on the tabs' clip, shown only while tabs are hidden beyond
/// an edge. The strip holds one and calls `update` after each frame application.
@MainActor final class TabEdgeFade {
    struct MaskGeometryKey: Equatable {
        let bounds: CGRect
        let start: CGFloat
        let fade: CGFloat
    }

    private static let opaqueColor = NSColor.black.cgColor
    private static let clearColor = NSColor.clear.cgColor
    private static let opaqueColors = Array(repeating: opaqueColor, count: 6)

    private weak var strip: TabStripView?
    let mask = CAGradientLayer()
    /// Edges whose fade is shown or fading in (`update`).
    private(set) var edges: (leading: Bool, trailing: Bool) = (false, false)
    private(set) var appliedMaskGeometry: MaskGeometryKey?
    /// The strip starts after a field in its row (``PaneTabRowFieldRow/followsField(_:)``).
    private var followsField: Bool { strip.map { PaneTabRowFieldRow.followsField($0) } ?? false }
    /// What the strip keeps before a tab it brings into view at its leading edge; nil: the fade's length.
    var leadingMargin: CGFloat? { followsField ? 0 : nil }
    private var generation = 0

    private static let maskActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "colors": NSNull(), "locations": NSNull(),
    ]

    init(strip: TabStripView) {
        self.strip = strip
        mask.startPoint = CGPoint(x: 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1, y: 0.5)
        mask.actions = Self.maskActions
    }

    /// Fades the strip's ends only while tabs are hidden beyond them: none
    /// on the leading edge at offset 0, none on the trailing edge at the
    /// end, none when every tab fits (rubber band past an end included). An
    /// edge's band fades in or out with the Motion `hover` token (a short
    /// crossfade under Reduce Motion, per the Motion policy); the mask comes off once no edge is faded, so a
    /// strip that fits renders with no offscreen pass.
    func update() {
        guard let strip else { return }
        let fadeMask = mask, tabsClip = strip.tabsClip
        let width = strip.viewportWidth
        var edges = width > 0
            ? TabScrollMath.fadedEdges(offset: strip.scrollOffset, contentWidth: strip.result.contentWidth, viewportWidth: width)
            : (leading: false, trailing: false)
        // The leading fade starts after the fixed pinned band, which never fades.
        let band = min(strip.scrollMapping.band, width)
        // After a field, a tab that starts at the edge is whole: the fade would dim it and soften no cut.
        if followsField, edges.leading, strip.result.slots.contains(where: { (band == 0 || !$0.isPinned) && abs($0.x - band - strip.scrollOffset) < 0.5 }) {
            edges.leading = false
        }
        let fade = min(strip.metrics.scrollFadeWidth, max(0, width - band) / 2) / max(width, 1)
        let start = band / max(width, 1)
        let maskKey = MaskGeometryKey(bounds: tabsClip.bounds, start: start, fade: fade)
        if appliedMaskGeometry != maskKey {
            if fadeMask.frame != tabsClip.bounds { fadeMask.frame = tabsClip.bounds }
            if appliedMaskGeometry?.start != start || appliedMaskGeometry?.fade != fade {
                fadeMask.locations = [
                    NSNumber(value: 0.0),
                    NSNumber(value: Double(start)),
                    NSNumber(value: Double(start)),
                    NSNumber(value: Double(start + fade)),
                    NSNumber(value: Double(1 - fade)),
                    NSNumber(value: 1.0),
                ]
            }
            appliedMaskGeometry = maskKey
        }
        guard edges != self.edges else { return }
        let wasFaded = self.edges.leading || self.edges.trailing
        let isFaded = edges.leading || edges.trailing
        self.edges = edges
        generation += 1
        let gen = generation
        let opaque = Self.opaqueColor
        let clear = Self.clearColor
        let colors = [opaque, opaque, edges.leading ? clear : opaque, opaque, opaque, edges.trailing ? clear : opaque]
        let hadMask = tabsClip.layer?.mask === fadeMask
        if isFaded, !hadMask { tabsClip.layer?.mask = fadeMask }
        let animates = strip.window != nil && (wasFaded || isFaded) && !Motion.isLiveResizing(strip.window) // in a live resize of its window the edge follows at once
        CATransaction.begin()
        CATransaction.setMainCompletion { [weak self] in
            guard let self, self.generation == gen, let strip = self.strip, !(self.edges.leading || self.edges.trailing) else { return }
            if strip.tabsClip.layer?.mask != nil { strip.tabsClip.layer?.mask = nil }
        }
        if animates {
            // A freshly installed mask starts from fully opaque, not from
            // the colors it had when it came off.
            Motion.tabs.set(fadeMask, "colors", to: colors, fade: .hover, from: hadMask ? nil : Self.opaqueColors)
        } else {
            if fadeMask.animation(forKey: "colors") != nil { fadeMask.removeAnimation(forKey: "colors") }
            Motion.tabs.transaction(nil) { fadeMask.colors = colors }
        }
        CATransaction.commit()
    }
}
