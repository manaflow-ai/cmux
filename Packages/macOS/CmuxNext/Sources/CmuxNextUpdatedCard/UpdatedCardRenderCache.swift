import AppKit
import CmuxNextDesign

/// Value-typed cache keys and in-place rim-mask helper for ``UpdatedCardView``.
@MainActor
enum UpdatedCardRenderCache {
    static let noActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "path": NSNull(),
        "backgroundColor": NSNull(), "hidden": NSNull(), "cornerRadius": NSNull(),
    ]

    struct MeasureKey: Equatable {
        var width: CGFloat
        var headline: String
        var copied: Bool
        var area: String?
        var line: String
        var loading: Bool
        /// Every spacing and type size the layout is measured in.
        var uiScale: CGFloat
        var titleSize: CGFloat
        var noteSize: CGFloat
        var closeSide: CGFloat
        var gap: CGFloat
    }

    struct RimMaskKey: Equatable {
        let bounds: NSRect
        let radius: CGFloat
        let hair: CGFloat
    }

    struct DrawKey: Equatable {
        let headline: String
        let copiedText: String
        let copied: Bool
        let area: String?
        let line: String
        let loading: Bool
        let titleSize: CGFloat
        let noteSize: CGFloat
        let noteWidth: CGFloat
        let inkR: CGFloat
        let inkG: CGFloat
        let inkB: CGFloat
        let inkA: CGFloat

        init?(text: UpdatedCardText, copied: Bool, loading: Bool, titleSize: CGFloat, noteSize: CGFloat, noteWidth: CGFloat) {
            guard let resolved = Palette.textPrimary.usingColorSpace(.extendedSRGB) else { return nil }
            headline = text.headline
            copiedText = text.copied
            self.copied = copied
            area = text.area
            line = text.line
            self.loading = loading
            self.titleSize = titleSize
            self.noteSize = noteSize
            self.noteWidth = noteWidth
            inkR = resolved.redComponent
            inkG = resolved.greenComponent
            inkB = resolved.blueComponent
            inkA = resolved.alphaComponent
        }
    }

    /// Updates a hairline mask along the rounded top (or bottom) edge of `bounds` in place.
    static func updateRimMask(_ mask: CAShapeLayer, bounds: NSRect, radius: CGFloat, hair: CGFloat, top: Bool) {
        mask.frame = bounds
        guard bounds.width > 0, bounds.height > 0 else { mask.path = nil; return }
        let clamped = max(0, min(radius, min(bounds.width, bounds.height) / 2))
        let outer = CGPath(roundedRect: bounds, cornerWidth: clamped, cornerHeight: clamped, transform: nil)
        let inner = CGPath(roundedRect: bounds.offsetBy(dx: 0, dy: top ? hair : -hair), cornerWidth: clamped,
                           cornerHeight: clamped, transform: nil)
        let path = CGMutablePath()
        path.addPath(outer)
        path.addPath(inner)
        mask.path = path
    }
}
