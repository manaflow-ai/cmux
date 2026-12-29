import AppKit

struct MacScreenTextWidthKey: Hashable {
    let text: String
    let font: NSFont
}

extension MacScreenToolbarView {
    private static let maxCachedTextWidths = 128

    /// Measured unpadded width of `text` in `font`, cached on this toolbar instance across layout passes.
    func cachedRawTextWidth(_ text: String, font: NSFont) -> CGFloat {
        let key = MacScreenTextWidthKey(text: text, font: font)
        if let cached = cachedTextWidths[key] { return cached }
        let width = NSAttributedString(string: text, attributes: [.font: font]).size().width
        if cachedTextWidths.count >= Self.maxCachedTextWidths { cachedTextWidths.removeAll(keepingCapacity: true) }
        cachedTextWidths[key] = width
        return width
    }
}
