import AppKit

/// Per-card cache for secondary-font CoreText string widths (`place` and `status`) in ``TabHoverCardView``,
/// avoiding repeated `(text as NSString).size(withAttributes:)` work across live 1s resource ticks while keeping
/// live font and `Metrics` invalidation exact.
@MainActor
struct TabHoverCardWidthCache {
    private var placeEntry: (text: String, font: NSFont, width: CGFloat)?
    private var statusEntry: (text: String, font: NSFont, width: CGFloat)?
    var measure: @MainActor (String, NSFont) -> CGFloat = TabHoverCardWidthCache.defaultMeasure

    static func defaultMeasure(_ text: String, font: NSFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    mutating func placeWidth(for place: String?, font: NSFont, textLeading: CGFloat,
                             restWidth: CGFloat, padding: CGFloat, maxWidth: CGFloat) -> CGFloat {
        guard let place, !place.isEmpty else { return restWidth }
        let width: CGFloat
        if let cached = placeEntry, cached.text == place, cached.font == font {
            width = cached.width
        } else {
            width = measure(place, font)
            placeEntry = (place, font, width)
        }
        return min(max(restWidth, (textLeading + width + padding).rounded(.up)), maxWidth)
    }

    mutating func statusWidth(for status: String, font: NSFont) -> CGFloat {
        if let cached = statusEntry, cached.text == status, cached.font == font {
            return cached.width
        }
        let width = measure(status, font)
        statusEntry = (status, font, width)
        return width
    }
}
