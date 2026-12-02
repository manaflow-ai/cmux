import AppKit
import CmuxNextDesign

/// The Extensions bubble's geometry, type and colors: Google Chrome 156's Extensions menu (the legacy
/// `ExtensionsMenuView` Chrome shows on macOS, measured on real Chrome 156 by the Chrome parity program,
/// hq `.cmux-scratch/chrome-parity/reference/{light,dark}/E-puzzle-menu-*.png`, 2x): a 320 point bubble
/// with the title "Extensions" and a close button, the extensions in sections by their access to the
/// site ("Full access", "Access requested", "No access needed", each with Chrome's line under it), one
/// 44 point row per extension (icon and name, pin, more options), a separator, then "Manage Extensions".
///
/// With the omnibar's standard look (``OmnibarStyle/drawsChromeMaterial``) the bubble draws Chrome's
/// opaque `kColorSysSurface` and inks (``BrowserMaterial``); with a glass look it keeps cmux's glass and
/// theme inks (``Palette``), as the page info bubble does. Colors are theme-scoped: read them inside
/// `performWithTheme`.
struct ExtensionsMenuStyle {
    /// The bubble's width: `views::DISTANCE_BUBBLE_PREFERRED_WIDTH` (extensions_menu_view.cc).
    let width: CGFloat = 320
    /// Chrome's dialog and bubble corner (`ShapeContextTokens::kDialogRadius`, 12).
    let cornerRadius: CGFloat = 12
    /// The dialog inset (`INSETS_DIALOG`): the title, section text and row highlights start here.
    let inset: CGFloat = 20
    /// The list scrolls above this height (`kMaxExtensionButtonsHeightDp`).
    let maxListHeight: CGFloat = 448
    /// The title row: "Extensions" with its baseline at 38 and the close button.
    let headerHeight: CGFloat = 44
    let titleBaseline: CGFloat = 38
    /// The close button's center, from the bubble's top right corner.
    let closeCenterFromRight: CGFloat = 28.25
    let closeCenterY: CGFloat = 30.75
    let closeButton: CGFloat = 24
    /// A section: `DISTANCE_CONTROL_LIST_VERTICAL` above its header, then the header and its
    /// explanation in 13 point lines of 20 (`CONTEXT_DIALOG_BODY_TEXT_SMALL`).
    let sectionTopPadding: CGFloat = 11
    let lineHeight: CGFloat = 20
    /// Space between a section's explanation and its first row.
    let sectionBottomPadding: CGFloat = 1
    /// An extension row and the footer row.
    let rowHeight: CGFloat = 44
    /// The row's trailing buttons (pin, more options): square, the row's height.
    let squareButton: CGFloat = 44
    /// The extensions' icons (16 in Chrome's 28 point icon box).
    let extensionIcon: CGFloat = 16
    /// Chrome's menu glyphs (pin, more, close, gear): `DISTANCE_EXTENSIONS_MENU_BUTTON_ICON_SIZE`, 20.
    let buttonIcon: CGFloat = 20
    /// The icon's center and the label's leading edge, from the highlight's leading edge (measured: icons centered
    /// 34 from the bubble's edge, names from 60; Chrome: a 28 icon box after the 20 inset, then 12 to the label).
    let iconCenter: CGFloat = 14
    let labelLeading: CGFloat = 40
    /// The empty state's height (no extensions installed; cmux's, Chrome hides the menu then).
    let emptyHeight: CGFloat = 112

    var titleFont: NSFont { Typography.system(size: 16, weight: .medium) }
    var sectionFont: NSFont { Typography.system(size: 13, weight: .semibold) }
    var descriptionFont: NSFont { Typography.system(size: 13) }
    /// Extension names and the footer.
    var labelFont: NSFont { Typography.system(size: 13) }

    /// Whether the bubble draws Chrome's opaque surface and inks (the omnibar's standard look).
    @MainActor static var drawsChromeMaterial: Bool { OmnibarStyle.drawsChromeMaterial }

    // Colors (theme-scoped). Chrome: kColorBubbleBackground = SysSurface, kColorPrimaryForeground =
    // SysOnSurface, kColorIcon = SysOnSurfaceSubtle, the HoverButton's hover = SysStateHoverOnSubtle
    // (#F2F2F2 / #363636 on the surface, measured), kColorSeparator = SysDivider.
    /// The bubble's opaque surface with Chrome's colors (nil: the glass alone).
    @MainActor static var chromeSurface: NSColor? { drawsChromeMaterial ? BrowserMaterial.current.surface.nsColor : nil } // theme-scoped
    @MainActor static var text: NSColor { drawsChromeMaterial ? BrowserMaterial.current.onSurface.nsColor : Palette.textPrimary } // theme-scoped
    @MainActor static var icon: NSColor { drawsChromeMaterial ? BrowserMaterial.current.onSurfaceSubtle.nsColor : Palette.textSecondary } // theme-scoped
    @MainActor static var hover: NSColor { drawsChromeMaterial ? BrowserMaterial.current.toolbarInkDropHover.nsColor : Palette.hoverFill } // theme-scoped
    @MainActor static var pressed: NSColor { drawsChromeMaterial ? BrowserMaterial.current.toolbarInkDropRipple.nsColor : Palette.pressedFill } // theme-scoped
    @MainActor static var separator: NSColor { drawsChromeMaterial ? BrowserMaterial.current.divider.nsColor : Palette.separator } // theme-scoped
    /// A pinned extension's pin (the "keep off" glyph): Chrome's `kColorExtensionMenuPinButtonIcon`, Google Blue
    /// 600 / 300 (measured #1973E8 / #669DF6); the theme's lit glyph with a glass look. No `BrowserMaterial` id
    /// carries it yet (asked in COORDINATION.md).
    @MainActor static var pinnedPin: NSColor { // theme-scoped
        guard drawsChromeMaterial else { return Palette.litGlyph }
        return BrowserMaterial.current.dark ? NSColor(srgbRed: 0x66 / 255, green: 0x9D / 255, blue: 0xF6 / 255, alpha: 1)
            : NSColor(srgbRed: 0x19 / 255, green: 0x73 / 255, blue: 0xE8 / 255, alpha: 1)
    }

    /// The style of every Extensions bubble.
    static let standard = ExtensionsMenuStyle()
}
