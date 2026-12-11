import AppKit

/// Where a rule puts a mark in its slot: the square the renderer draws the mark's view box into.
nonisolated struct MarkPlacement: Equatable, Sendable {
    /// That square's side as a share of the slot's.
    var scale: CGFloat
    /// That square's center from the slot's center, as a share of the slot (y down).
    var offset: CGPoint = .zero

    /// The square for `slot` (a top-left-origin rect): pass it to ``AgentBrandRenderer/draw``.
    func rect(in slot: CGRect) -> CGRect {
        let side = slot.width * scale
        return CGRect(x: slot.midX + offset.x * slot.width - side / 2, y: slot.midY + offset.y * slot.height - side / 2,
                      width: side, height: side)
    }

    /// A rect in the mark's units (``MarkInk``) in the slot's units (0...1).
    func placed(_ rect: CGRect) -> CGRect {
        CGRect(x: 0.5 + offset.x + (rect.minX - 0.5) * scale, y: 0.5 + offset.y + (rect.minY - 0.5) * scale,
               width: rect.width * scale, height: rect.height * scale)
    }
}

/// The shape a keyline rule sorts a mark into, from its hull and its aspect.
nonisolated enum MarkShapeClass: String, Sendable {
    /// The hull fills its box: a filled square or a block glyph (OpenCode, Aider).
    case square
    /// The hull is a disc or near it: a ring, a burst, a globe (OpenAI, Claude, Browser Use).
    case round
    /// The hull is a star or a triangle: its points reach the box, its body does not (Gemini, the cursor).
    case point
    /// One side is at least 1.3 times the other (Amp's wordmark, Ollama).
    case long

    init(_ ink: MarkInk) {
        let aspect = ink.box.width / ink.box.height
        let fill = ink.hull / (ink.box.width * ink.box.height)
        if aspect >= 1.3 || aspect <= 1 / 1.3 {
            self = .long
        } else if fill >= 0.88 {
            self = .square
        } else if fill >= 0.68 {
            self = .round
        } else {
            self = .point
        }
    }

    /// The ink's longer side as a share of the slot: Material's keylines on a 24 grid, one unit in (its 18 square,
    /// 20 circle and 20 x 16 rectangles hold the same area; a star needs more to hold it).
    var live: CGFloat {
        switch self {
        case .square: 17.0 / 24
        case .round: 19.0 / 24
        case .point: 21.0 / 24
        case .long: 20.0 / 24
        }
    }
}

/// Padding rules for the agent marks, each changing one thing (``axis``). A rule is a pure function of the mark's
/// ink (``MarkInk``) and the slot: ``placement(of:slot:pixelsPerPoint:legacyFill:)``.
nonisolated enum MarkPaddingRule: String, CaseIterable, Sendable {
    /// Before any padding: the owner's tight crop across the slot (tabs drew it at 82%).
    case current
    /// The ink's longer side is 75% of the slot for every mark (a 12.5% inset, the icon pack's 18 of 24 live area).
    case uniform
    /// The live area depends on the shape's class (``MarkShapeClass``).
    case keyline
    /// Every mark holds the same ink area, its longer side kept between 62.5% and 87.5%.
    case equalInk
    /// The catalog's rule (manifest `optics`): the view box as generated, across the slot.
    case catalog
    /// Uniform, but the inset grows with the slot: 84% of a 12 pt slot, 70% of a 32 pt one.
    case sizeAware
    /// Every mark's convex hull holds the same area, trimmed a little for dense ink; centered halfway to the centroid.
    case envelope
    /// Envelope, larger in small slots, the ink's box rounded to whole device pixels.
    case envelopeSnap
    /// Every mark's low-pass silhouette (``MarkInk/footprint(_:filter:)``) has the same side.
    case footprint

    var title: String {
        switch self {
        case .current: "Current"
        case .uniform: "Uniform inset"
        case .keyline: "Keyline by shape"
        case .equalInk: "Equal ink"
        case .catalog: "Catalog hybrid"
        case .sizeAware: "Size-aware inset"
        case .envelope: "Envelope"
        case .envelopeSnap: "Envelope, pixel fit"
        case .footprint: "Low-pass footprint"
        }
    }

    /// What this rule holds equal across marks, in a phrase.
    var axis: String {
        switch self {
        case .current: "tight crop fills the slot"
        case .uniform: "same bbox, 12.5% inset"
        case .keyline: "bbox by shape class"
        case .equalInk: "same ink area, capped"
        case .catalog: "(bbox x ink)^1/4, cap 87.5%"
        case .sizeAware: "same bbox, inset by slot size"
        case .envelope: "same hull area, centroid lean"
        case .envelopeSnap: "hull + slot size + whole pixels"
        case .footprint: "same blurred silhouette"
        }
    }

    /// Where the rule draws a mark whose ink is `ink` in a square slot of `slot` points.
    ///
    /// - Parameters:
    ///   - pixelsPerPoint: the screen's scale; only ``envelopeSnap`` reads it.
    ///   - legacyFill: the share of the slot the surface gave the tight crop before padding (tabs 0.82, menus and
    ///     rows 1); only ``current`` reads it.
    func placement(of ink: MarkInk, slot: CGFloat, pixelsPerPoint: CGFloat = 2, legacyFill: CGFloat = 1) -> MarkPlacement {
        switch self {
        case .current:
            let crop = ink.crop ?? ink.square
            let scale = legacyFill / max(crop.width, crop.height)
            return MarkPlacement(scale: scale, offset: CGPoint(x: (0.5 - crop.midX) * scale, y: (0.5 - crop.midY) * scale))
        case .catalog:
            return MarkPlacement(scale: 1)
        case .uniform:
            return ink.placed(extent: 0.75)
        case .keyline:
            return ink.placed(extent: MarkShapeClass(ink).live)
        case .equalInk:
            let share: CGFloat = 0.22 / ink.area
            let extent: CGFloat = share.squareRoot() * ink.extent
            return ink.placed(extent: min(max(extent, 0.625), 0.875))
        case .sizeAware:
            return ink.placed(extent: Self.ramp(slot, small: 0.84, large: 0.70))
        case .envelope:
            return ink.placed(extent: ink.envelopeExtent(), lean: 0.5, edge: 0.04)
        case .envelopeSnap:
            let pixels = slot * pixelsPerPoint
            let wanted = ink.envelopeExtent(factor: Self.ramp(slot, small: 1.06, large: 0.94))
            var placement = ink.placed(extent: max(1, (wanted * pixels).rounded()) / pixels, lean: 0.5, edge: 0.04)
            let box = placement.placed(ink.box)
            placement.offset.x += Self.snap(low: box.minX, length: box.width, pixels: pixels)
            placement.offset.y += Self.snap(low: box.minY, length: box.height, pixels: pixels)
            return placement
        case .footprint:
            let target: CGFloat = 0.56
            var low: CGFloat = 0.64, high: CGFloat = 0.875
            func side(_ extent: CGFloat) -> CGFloat { ink.footprint(ink.placed(extent: extent)) }
            if side(high) <= target {
                low = high
            } else if side(low) < target {
                for _ in 0..<10 {
                    let middle = (low + high) / 2
                    if side(middle) < target { low = middle } else { high = middle }
                }
                low = (low + high) / 2
            }
            return ink.placed(extent: low, lean: 0.5, edge: 0.04)
        }
    }

    /// `small` at a 12 pt slot or less, `large` at 32 pt or more, a straight line between.
    static func ramp(_ slot: CGFloat, small: CGFloat, large: CGFloat) -> CGFloat {
        small + (large - small) * min(max((slot - 12) / 20, 0), 1)
    }

    /// How far to move one axis (a share of the slot) so the ink's edges sit on whole pixels when its length is a
    /// whole number of pixels, else its center on a half pixel. The slot itself sits on whole pixels.
    static func snap(low: CGFloat, length: CGFloat, pixels: CGFloat) -> CGFloat {
        let size = length * pixels
        let center = (low + length / 2) * pixels
        let snapped: CGFloat
        if abs(size - size.rounded()) < 0.02 {
            let half = (size.rounded() / 2).truncatingRemainder(dividingBy: 1)
            snapped = (center - half).rounded() + half
        } else {
            snapped = (center * 2).rounded() / 2
        }
        return (snapped - center) / pixels
    }
}

nonisolated extension MarkInk {
    /// Scales the ink's longer side to `extent` of the slot and centers it.
    ///
    /// - Parameters:
    ///   - lean: how far the centered point moves from the box's center toward the ink's centroid (0 centers the
    ///     box, 1 the mass).
    ///   - edge: the margin the ink keeps from the slot's edge after the lean.
    func placed(extent wanted: CGFloat, lean: CGFloat = 0, edge: CGFloat = 0) -> MarkPlacement {
        let scale = wanted / extent
        func axis(center: CGFloat, mass: CGFloat, low: CGFloat, length: CGFloat) -> CGFloat {
            let anchor = center + (mass - center) * lean
            var offset = (0.5 - anchor) * scale
            let inkLow = 0.5 + offset + (low - 0.5) * scale
            let inkHigh = inkLow + length * scale
            if length * scale >= 1 - 2 * edge {
                offset += 0.5 - (inkLow + inkHigh) / 2
            } else if inkLow < edge {
                offset += edge - inkLow
            } else if inkHigh > 1 - edge {
                offset -= inkHigh - (1 - edge)
            }
            return offset
        }
        return MarkPlacement(scale: scale, offset: CGPoint(
            x: axis(center: box.midX, mass: centroid.x, low: box.minX, length: box.width),
            y: axis(center: box.midY, mass: centroid.y, low: box.minY, length: box.height)
        ))
    }

    /// The longer side at which the hull's area matches a square of 66.5% x `factor` of the slot: a disc is drawn
    /// 1.13 times a square's side, a triangle 1.41 times. Ink denser than 60% of its hull reads heavier and is
    /// trimmed (density to the power 0.12). Kept between 64% and 87.5%.
    func envelopeExtent(factor: CGFloat = 1) -> CGFloat {
        let shape = hull / (extent * extent)
        let density = area / hull
        let ratio: CGFloat = density / 0.6
        let trim: CGFloat = pow(ratio, 0.12)
        let wanted: CGFloat = 0.665 * factor / (shape.squareRoot() * trim)
        return min(max(wanted, 0.64), 0.875)
    }
}
