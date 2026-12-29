import AppKit
import CmuxNextDesign

/// Per-draw-pass CoreGraphics drawing context and hoisted typography/attributes for ``VerticalTabListView``.
@MainActor
struct VerticalTabDraw {
    let ctx: CGContext
    let bodyFont: NSFont, boldFont: NSFont
    let bodyHeight: CGFloat, boldHeight: CGFloat
    let textPrimary: NSColor, textSecondary: NSColor, textTertiary: NSColor
    let selectedAttrs: [NSAttributedString.Key: Any], unselectedAttrs: [NSAttributedString.Key: Any]

    init(ctx: CGContext, truncatingStyle: NSParagraphStyle) {
        self.ctx = ctx
        let body = Typography.body
        let bold = Typography.bodyEmphasized
        let primary = Palette.textPrimary
        let secondary = Palette.textSecondary
        bodyFont = body
        boldFont = bold
        bodyHeight = ceil(body.ascender - body.descender + body.leading)
        boldHeight = ceil(bold.ascender - bold.descender + bold.leading)
        textPrimary = primary
        textSecondary = secondary
        textTertiary = Palette.textTertiary
        selectedAttrs = [.font: bold, .foregroundColor: primary, .paragraphStyle: truncatingStyle]
        unselectedAttrs = [.font: body, .foregroundColor: secondary, .paragraphStyle: truncatingStyle]
    }

    func fillRoundedRect(_ rect: CGRect, radius: CGFloat, color: NSColor) {
        guard rect.width > 0, rect.height > 0 else { return }
        ctx.setFillColor(color.cgColor)
        let clamped = max(0, min(radius, min(rect.width, rect.height) / 2))
        if clamped > 0 {
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil))
            ctx.fillPath()
        } else {
            ctx.fill(rect)
        }
    }

    func strokeRoundedRect(_ rect: CGRect, radius: CGFloat, lineWidth: CGFloat, color: NSColor) {
        guard rect.width > 0, rect.height > 0, lineWidth > 0 else { return }
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(lineWidth)
        let clamped = max(0, min(radius, min(rect.width, rect.height) / 2))
        if clamped > 0 {
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil))
            ctx.strokePath()
        } else {
            ctx.stroke(rect)
        }
    }

    func drawClippedGradient(_ gradient: NSGradient, in rect: CGRect, radius: CGFloat, angle: CGFloat) {
        guard rect.width > 0, rect.height > 0 else { return }
        let clamped = max(0, min(radius, min(rect.width, rect.height) / 2))
        ctx.saveGState()
        if clamped > 0 {
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: clamped, cornerHeight: clamped, transform: nil))
            ctx.clip()
        } else {
            ctx.clip(to: rect)
        }
        gradient.draw(in: rect, angle: angle)
        ctx.restoreGState()
    }

    func drawGroupRim(in pill: CGRect, radius: CGFloat, hairline: CGFloat, opaque: Bool,
                      separator: NSColor, gradient: NSGradient?, angle: CGFloat) {
        guard hairline > 0, pill.width > hairline * 2, pill.height > hairline * 2 else { return }
        let outerR = max(0, min(radius, min(pill.width, pill.height) / 2))
        let inner = pill.insetBy(dx: hairline, dy: hairline)
        let innerR = max(0, min(radius - hairline, min(inner.width, inner.height) / 2))
        let outerPath = CGPath(roundedRect: pill, cornerWidth: outerR, cornerHeight: outerR, transform: nil)
        let innerPath = CGPath(roundedRect: inner, cornerWidth: innerR, cornerHeight: innerR, transform: nil)
        if opaque {
            ctx.setFillColor(separator.cgColor)
            ctx.addPath(outerPath)
            ctx.addPath(innerPath)
            ctx.fillPath(using: .evenOdd)
        } else {
            ctx.saveGState()
            ctx.addPath(outerPath)
            ctx.addPath(innerPath)
            ctx.clip(using: .evenOdd)
            gradient?.draw(in: pill, angle: angle)
            ctx.restoreGState()
        }
    }

    func drawPlus(center: CGPoint, arm: CGFloat, color: NSColor, pixel: (CGFloat) -> CGFloat) {
        ctx.saveGState()
        ctx.setStrokeColor(color.cgColor)
        ctx.setLineWidth(1.25)
        ctx.setLineCap(.round)
        ctx.move(to: CGPoint(x: pixel(center.x - arm), y: pixel(center.y)))
        ctx.addLine(to: CGPoint(x: pixel(center.x + arm), y: pixel(center.y)))
        ctx.move(to: CGPoint(x: pixel(center.x), y: pixel(center.y - arm)))
        ctx.addLine(to: CGPoint(x: pixel(center.x), y: pixel(center.y + arm)))
        ctx.strokePath()
        ctx.restoreGState()
    }
}
