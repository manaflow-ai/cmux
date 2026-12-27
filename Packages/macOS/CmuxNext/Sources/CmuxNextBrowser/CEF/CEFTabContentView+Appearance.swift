import AppKit

extension CEFTabContentView {
    /// Whether the view turned between light and dark since it last asked, and remembers the answer. AppKit also
    /// calls the appearance hook with no change (entering a window), and only a real change resends a page's
    /// background (``CEFTab/pageThemeDidChange(appearanceChanged:)``): otherwise a read in flight got a second one.
    func appearanceTurned() -> Bool {
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        defer { heardDarkAppearance = dark }
        return heardDarkAppearance.map { $0 != dark } ?? false
    }
}
