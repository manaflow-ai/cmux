import AppKit
import CmuxNextIcons

/// The Downloads button's progress ring (`ChromeIconButton.progress`), sized from the toolbar's glyph box, not from
/// the button's hover box, so the button reads as large as its neighbors at every density (Lawrence 2026-12-08:
/// "download button needs to be consistently sized (i'm in compact mode)"). The ring took the hover box less 2.5 pt
/// before: at Compact it nearly filled the box, about twice the ink of the glyphs beside it.
@MainActor final class ToolbarProgressRing {
    /// The ring's outer side over the glyph box: the idle Downloads glyph's ink (its fit, 14.4 of its 24-unit grid),
    /// so the button keeps one size when a download starts and when it ends.
    static let outerRatio: CGFloat = 14.4 / 24
    /// The stroke over the glyph box (1.8 of 24 units: 1.6 pt on Compact's 21 pt box).
    static let lineRatio: CGFloat = 1.8 / 24
    /// The running arrow's glyph side over the box while the ring shows. Its ink is half its side (fit 12 of 24), so
    /// it draws 8.4 of 24 units of arrow, 1.2 units clear of the ring's inside on each end.
    static let glyphRatio: CGFloat = 0.7

    /// The box the ring is sized from: the glyph's, but never under the arrow's drawn box. Icons draw at least
    /// `CGFloat.iconFloor` (12 pt), so under a 17.1 pt glyph box (a small custom density or Interface Size) the ring
    /// follows the arrow's floor and stays clear of it.
    static func ringBox(glyphBox: CGFloat) -> CGFloat { max(glyphBox, CGFloat.iconFloor / glyphRatio) }

    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    /// The outer side of the ring as last drawn (the stroke included); 0 before the first draw.
    private(set) var outerSide: CGFloat = 0
    var isShown: Bool { !arc.isHidden && arc.superlayer != nil }

    init() {
        for ring in [track, arc] {
            ring.fillColor = nil
            ring.lineCap = .round
            ring.isHidden = true
            ring.actions = ["strokeEnd": NSNull(), "path": NSNull(), "strokeColor": NSNull(), "hidden": NSNull(),
                            "lineWidth": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull()]
        }
    }

    func hide() {
        track.isHidden = true
        arc.isHidden = true
    }

    /// Draws `progress` (0...1 from the top, clockwise; negative: a short arc for an unknown size) centered in
    /// `layer`, around a glyph box of `glyphBox` points.
    func show(_ progress: Double, in layer: CALayer, flipped: Bool, glyphBox: CGFloat, track trackColor: CGColor, arc arcColor: CGColor) {
        if arc.superlayer !== layer {
            layer.addSublayer(track)
            layer.addSublayer(arc)
        }
        // No implicit animation: the ring follows the bytes in steps (motion: allow, it never animates).
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let bounds = layer.bounds
        let box = Self.ringBox(glyphBox: glyphBox)
        let line = box * Self.lineRatio
        outerSide = min(box * Self.outerRatio, bounds.width, bounds.height)
        let path = CGMutablePath()
        // From 12 o'clock, clockwise on screen: in a flipped view y grows down,
        // so the top is -90° and a growing angle turns clockwise.
        let top: CGFloat = flipped ? -.pi / 2 : .pi / 2
        path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: max(0, (outerSide - line) / 2),
                    startAngle: top, endAngle: flipped ? top + 2 * .pi : top - 2 * .pi, clockwise: !flipped)
        for ring in [track, arc] {
            ring.frame = bounds
            ring.path = path
            ring.lineWidth = line
            ring.isHidden = false
        }
        track.strokeColor = trackColor
        arc.strokeColor = arcColor
        arc.strokeStart = 0
        arc.strokeEnd = progress < 0 ? 0.2 : CGFloat(max(0.02, min(1, progress)))
        CATransaction.commit()
    }
}
