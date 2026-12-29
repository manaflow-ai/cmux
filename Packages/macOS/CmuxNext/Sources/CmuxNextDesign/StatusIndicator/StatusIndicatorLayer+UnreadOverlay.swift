import QuartzCore

/// An unread cue combined onto an active loading/working status indicator (`StatusIndicatorLayer.unreadOverlay`).
public nonisolated enum StatusIndicatorUnreadOverlay: Hashable, Sendable {
    /// No combined unread cue.
    case none
    /// Centered blue unread dot inside the rotating spinner ring. Glyphs without a wide enough hollow ring
    /// interior (`.braille`, `.native`, `.dot`, `.dots`, `.bars`, or thick strokes) fall back to tinting in
    /// the unread blue so the cue never overlaps the spinner or disappears.
    case centerDot
    /// Draws the spinner itself in the unread blue color (`Tint.unread`).
    case tintSpinner
}

struct StatusCenterDotGeometryKey: Equatable {
    let size: CGSize
    let scale: CGFloat
}

extension StatusIndicatorLayer {
    /// Whether `plan.glyph` is a true hollow ring that cleanly frames a centered unread dot.
    var isHollowRingGlyph: Bool {
        switch plan.glyph {
        case .arc, .ring, .mark(.vector(.idle)): true
        case .none, .native, .braille, .dot, .check, .dots, .bars, .mark: false
        }
    }

    /// Whether `rect` has enough hollow interior (at least 5 pt, leaving ≥1 pt air on each side of a ≥3 pt dot).
    func supportsCenterUnreadDot(in rect: CGRect) -> Bool {
        guard isHollowRingGlyph, rect.width > 0 else { return false }
        return rect.width - 2 * config.settings.thickness >= 5.0
    }

    /// Whether the main spinner glyph should take the unread blue ink.
    var tintsGlyphUnread: Bool {
        guard plan.glyph != .none else { return false }
        switch unreadOverlay {
        case .none: return false
        case .tintSpinner: return true
        case .centerDot: return !supportsCenterUnreadDot(in: glyphRect)
        }
    }

    /// The color the primary glyph paints in `colors`, applying `.tintSpinner` (or the non-ring fallback).
    func resolvedGlyphColor(in colors: Colors) -> CGColor {
        tintsGlyphUnread ? colors.color(for: .unread) : colors.color(for: plan.tint)
    }

    /// Rebuilds or removes the centered unread dot sublayer inside `rect` (the spinner's square).
    /// The dot sits on `layer` as a sibling of `glyphLayer` so it never rotates with the arc.
    func rebuildUnreadOverlay(in rect: CGRect) {
        guard unreadOverlay == .centerDot, supportsCenterUnreadDot(in: rect) else {
            removeCenterDot()
            return
        }
        let thickness = config.settings.thickness
        let innerHole = rect.width - 2 * thickness
        let standalone = dotDiameter ?? (rect.width * config.dotScale)
        // Target a centered dot that leaves generous air between the dot and the inner arc edge:
        // 10 pt compact (7 pt hole) -> 4 pt dot (1.5 pt air); 12 pt comfortable (9 pt hole) -> 5 pt at 2x / 4 pt at 1x.
        let scale = max(1, contentsScale)
        let maxDot = min(standalone * 0.625, innerHole - 2.0)
        var sidePx = max((3.0 * scale).rounded(), (min(maxDot, max(3.0, innerHole - 3.0)) * scale).rounded())
        let rectPx = (rect.width * scale).rounded()
        // Match pixel parity with `rect.width` so `(rectPx - sidePx)` is even and the dot centers symmetrically at 1x and 2x.
        if Int(rectPx - sidePx) % 2 != 0 {
            let grown = sidePx + 1
            if grown <= (maxDot * scale).rounded(.down) {
                sidePx = grown
            } else if sidePx - 1 >= (3.0 * scale).rounded() {
                sidePx -= 1
            }
        }
        let side = sidePx / scale
        let x = ((rect.midX - side / 2) * scale).rounded() / scale
        let y = ((rect.midY - side / 2) * scale).rounded() / scale
        let dotFrame = CGRect(x: x, y: y, width: side, height: side)
        let dot = makeCenterDot(frame: dotFrame)
        let geomKey = StatusCenterDotGeometryKey(size: dotFrame.size, scale: contentsScale)
        if centerDotGeometryKey != geomKey || dot.path == nil {
            dot.path = CGPath(ellipseIn: dot.bounds, transform: nil)
            centerDotGeometryKey = geomKey
        }
        if dot.strokeColor != nil { dot.strokeColor = nil }
        if dot.lineWidth != 0 { dot.lineWidth = 0 }
        let nextFill = colors?.color(for: .unread)
        if dot.fillColor != nextFill { dot.fillColor = nextFill }
    }

    /// Applies the unread blue color to the centered dot sublayer when present.
    func applyUnreadOverlayColor(_ colors: Colors) {
        guard let dot = centerDotLayer else { return }
        let nextFill = colors.color(for: .unread)
        if dot.fillColor != nextFill { dot.fillColor = nextFill }
    }

    private func makeCenterDot(frame: CGRect) -> CAShapeLayer {
        let dot = centerDotLayer ?? {
            let dot = CAShapeLayer()
            dot.actions = Self.noActions
            dot.strokeColor = nil
            dot.lineWidth = 0
            layer.addSublayer(dot)
            centerDotLayer = dot
            return dot
        }()
        if dot.contentsScale != contentsScale { dot.contentsScale = contentsScale }
        if dot.frame != frame { dot.frame = frame }
        return dot
    }

    func removeCenterDot() {
        centerDotLayer?.removeFromSuperlayer()
        centerDotLayer = nil
        centerDotGeometryKey = nil
    }
}
