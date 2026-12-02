public import AppKit
public import CmuxNextDesign

/// Chrome 156's bubble colours for browser panes in the standard look (the bookmark star bubble, the downloads
/// bubble): ``BrowserMaterial`` where it has the Chromium id, and the ids it does not carry yet as measured on real
/// Chrome 156.0.8078.80 (lane R references `B-star-bubble`, `D-*`, light and dark, 2x). Lane D2 asked lane B to add
/// the missing ids to `tokens.browser_material` (COORDINATION.md 2026-12-02T18:11Z); they move there, this stays the
/// one place a bubble reads them.
///
/// Read ``current`` inside `performWithTheme` (theme-scoped, as every `Palette` token).
public struct ChromeBubbleColors {
    public let dark: Bool
    /// `kColorSysSurface`: the bubble's ground.
    public let surface: NSColor
    /// `kColorSysOnSurface`: titles, names, field text.
    public let onSurface: NSColor
    /// `kColorSysOnSurfaceSubtle`: secondary lines, row buttons, Close.
    public let onSurfaceSubtle: NSColor
    /// `kColorSysPrimary`: the filled button, the progress line.
    public let primary: NSColor
    /// `kColorSysOnPrimary`: the filled button's title.
    public let onPrimary: NSColor
    /// `kColorSysTonalContainer` / `kColorSysOnTonalContainer`: the tonal button (Remove).
    public let tonalContainer: NSColor
    public let onTonalContainer: NSColor
    /// `kColorSysNeutralOutline`: a text field's and a combobox's 1 pt border.
    public let fieldBorder: NSColor
    /// The 2 pt ring of the focused field, as Chrome draws it on macOS (measured).
    public let fieldFocusRing: NSColor
    /// The bookmark bubble's image well: its border and its ground.
    public let wellBorder: NSColor
    public let wellFill: NSColor
    /// `kColorDownloadBubbleRowHover` (measured).
    public let rowHover: NSColor
    /// The progress line's track under a row (measured: the outline at Chrome's track alpha).
    public let progressTrack: NSColor
    /// `kColorSysError`: a blocked or failed download's icon and line.
    public let error: NSColor
    /// The footer's external-link glyph (`kColorIcon` in the bubble footer, measured #80868B in both).
    public let footerIcon: NSColor

    /// Chrome's light or dark set.
    public static func set(dark: Bool) -> ChromeBubbleColors {
        let material = BrowserMaterial.set(dark: dark)
        // colour-allow: Chrome 156 measured values for ids BrowserMaterial does not carry yet (lane B asked)
        func hex(_ light: UInt32, _ dark: UInt32) -> NSColor {
            let value = material.dark ? dark : light
            return NSColor(srgbRed: CGFloat(value >> 16 & 0xFF) / 255, green: CGFloat(value >> 8 & 0xFF) / 255,
                           blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        }
        return ChromeBubbleColors(
            dark: dark,
            surface: material.surface.nsColor,
            onSurface: material.onSurface.nsColor,
            onSurfaceSubtle: material.onSurfaceSubtle.nsColor,
            primary: material.primary.nsColor,
            onPrimary: hex(0xFFFFFF, 0x062E6F),
            tonalContainer: hex(0xD3E3FD, 0x014A77),
            onTonalContainer: hex(0x041E49, 0xC2E7FF),
            fieldBorder: hex(0xC7C7C7, 0x757575),
            fieldFocusRing: hex(0x1967D2, 0x669DF6),
            wellBorder: hex(0xE1E3E1, 0x444746),
            wellFill: hex(0xFFFFFF, 0x000000),
            rowHover: hex(0xF2F2F2, 0x363636),
            progressTrack: material.onSurface.nsColor.withAlphaComponent(dark ? 0.445 : 0.251),
            error: hex(0xB3261E, 0xF2B8B5),
            footerIcon: hex(0x80868B, 0x80868B))
    }

    /// Chrome's set for the active theme scope (theme-scoped).
    @MainActor public static var current: ChromeBubbleColors { set(dark: BrowserMaterial.current.dark) }

    /// The browser pane draws Chrome's materials (the standard flat look); glass and transparent looks keep the
    /// theme's menu glass and inks.
    @MainActor public static var drawsChrome: Bool { OmnibarStyle.drawsChromeMaterial }
}

public extension NSView {
    /// Where Chrome hangs a location-bar bubble (the bookmark star bubble, the zoom bubble, the find bar) for a view
    /// in a browser pane's omnibox: a point anchor in screen space whose right edge is the omnibox's right edge + 3
    /// and which a below-placed popup with the 4 pt popup gap hangs from the omnibox's bottom edge (measured on lane
    /// R's `B-star-bubble`, `B-findbar`). Nil outside an omnibox.
    var chromeLocationBubbleAnchor: CGRect? {
        var view: NSView? = self
        while let current = view, !(current is AddressBarView) { view = current.superview }
        guard let bar = view as? AddressBarView, let window = bar.window else { return nil }
        let pill = bar.pill
        let rect = window.convertToScreen(pill.convert(pill.bounds, to: nil))
        return CGRect(x: rect.maxX + FindBarView.Chrome.trailingOutset - 1, y: rect.minY + 4, width: 1, height: 1)
    }
}

/// Strings of Chrome's bubbles other modules show (the bookmark bubble).
public nonisolated enum ChromeBubbleStrings {
    /// A bubble's Close (X) button.
    public static var close: String { Strings.bubbleClose }
}
