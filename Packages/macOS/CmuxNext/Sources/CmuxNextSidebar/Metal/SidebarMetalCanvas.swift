import AppKit

/// Holds the Metal list under the scroll view's clip, as large as the clip: the list's own view stays on top and
/// takes every click, hover, drag, menu and key as today, and VoiceOver reads the list's row views, never this.
final class SidebarMetalCanvas: NSView {
    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}

/// Where the row view templates the Metal list draws from stand (`SidebarMetalTemplates`): inside the list, so they
/// resolve the list's appearance and theme scope as its rows do, invisible, out of hit testing and VoiceOver.
final class SidebarMetalShelf: NSView {
    /// A theme repaint reached the shelf (`ThemeRepaint` runs every view's `viewDidChangeEffectiveAppearance`, as it
    /// does the list's row views): its palette, accent or appearance changed (`SidebarMetalList.themeChanged`).
    var onThemeChange: (() -> Void)?

    nonisolated override var isFlipped: Bool { true }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onThemeChange?()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityChildren() -> [Any]? { [] }
}
