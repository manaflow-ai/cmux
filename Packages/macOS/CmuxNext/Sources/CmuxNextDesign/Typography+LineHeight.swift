public import AppKit

extension Typography {
    private static let lineHeightLayoutManager = NSLayoutManager()

    /// Default line height for `font`, reusing a single `@MainActor` `NSLayoutManager`
    /// rather than allocating a fresh `NSLayoutManager()` on each layout pass.
    public static func defaultLineHeight(for font: NSFont) -> CGFloat {
        lineHeightLayoutManager.defaultLineHeight(for: font)
    }
}
