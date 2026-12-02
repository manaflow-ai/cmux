import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Page Info geometry and colors: the agent pane's menu tokens (dp-738189f94e). Rows sit on the
/// menu grid (``MenuMetrics``: highlight 5 in from the popup edge, icon at 15 in a 14 box, label
/// after it, ``GlassMenuMaterial/rowHeight`` rows), type from `Typography`, colors from `Palette`.
/// cmux has no accent color, so "on" toggles and links use the foreground ink; the one saturated
/// hue stays reserved for driver state.
enum PageInfoStyle {
    /// Whether the bubble draws Google Chrome 156's page info bubble (the omnibar's standard look; Chrome parity program
    /// 2026-12-02): Chrome's opaque `kColorBubbleBackground` surface, its ink and focus colours, 320 wide, 12 corners.
    @MainActor static var drawsChromeMaterial: Bool { OmnibarStyle.drawsChromeMaterial }
    /// The page info bubble is at least 320 points wide: Chrome's `PageInfoViewFactory::kMinBubbleWidth` (320) at every
    /// density with Chrome's colours.
    @MainActor static var bubbleWidth: CGFloat { drawsChromeMaterial || Metrics.density == .compact ? 320 : 344 }
    /// A one-line row: the menu row (28) at every density.
    static var rowHeight: CGFloat { GlassMenuMaterial.rowHeight }
    static var rowHeightWithSubtitle: CGFloat { Metrics.sidebarRowHeightWithSubtitle + Metrics.panelInset }
    /// The card's inset around its rows, both sides together: the menu highlight inset on each.
    static var inset: CGFloat { MenuMetrics.highlightInset * 2 }
    /// From a row's leading edge to its icon (or a header's title): the menu's 15 from the popup edge.
    static var rowInset: CGFloat { MenuMetrics.iconX - MenuMetrics.highlightInset }
    /// From a row's trailing edge to its chevron or switch: the menu's 12 from the popup edge.
    static var trailingInset: CGFloat { MenuMetrics.trailing - MenuMetrics.highlightInset }
    /// From a row's leading edge to its text column (icon column + gap), for notes under a row.
    static var textLeading: CGFloat { MenuMetrics.textX(iconColumn: true) - MenuMetrics.highlightInset }
    static var iconSize: CGFloat { MenuMetrics.iconSize }
    static var iconGap: CGFloat { MenuMetrics.iconGap }
    /// How far left of the omnibar chip the bubble opens (its anchor, unchanged by the menu grid).
    static var anchorInset: CGFloat { Metrics.panelInset }
    /// Chrome's dialog corner (`ShapeContextTokens::kDialogRadius`, kMediumSmall 12), else the menu glass's.
    @MainActor static var cornerRadius: CGFloat { drawsChromeMaterial ? 12 : GlassMenuMaterial.cornerRadius }
    /// A small icon button's corner (close, back; `PageInfoIconButton`, ``iconButtonSide`` tall): the chrome's
    /// small-button roundness, as the bubble's chips round.
    static var buttonCornerRadius: CGFloat { Metrics.buttonCornerRadius(proportionalTo: iconButtonSide) }
    /// The side of a square icon button: a row less two points each side.
    static var iconButtonSide: CGFloat { rowHeight - 4 }
    static var spacing: CGFloat { MenuMetrics.iconGap }
    /// A switch that fits a 28 row at every density (the agent pane's small switch).
    static var toggleSize: CGSize { CGSize(width: 32, height: 18) }

    static var titleFont: NSFont { Typography.bodyEmphasized }
    static var captionFont: NSFont { Typography.caption }

    // With Chrome's colours: `kColorBubbleBackground` = SysSurface, text `kColorPrimaryForeground` = SysOnSurface,
    // subtitles and icons SysOnSurfaceSubtle (`kColorPageInfoSubtitleForeground`, `kColorIcon`), row hover
    // SysStateHoverOnSubtle, focus SysStateFocusRing (ui/color/material_ui_color_mixer.cc:44, :87, :124-133).
    /// The bubble's opaque surface with Chrome's colours (nil: the menu glass alone).
    @MainActor static var chromeSurface: NSColor? { drawsChromeMaterial ? BrowserMaterial.current.surface.nsColor : nil } // theme-scoped
    @MainActor static var background: NSColor { drawsChromeMaterial ? BrowserMaterial.current.surface.nsColor : Palette.elevatedBackground } // theme-scoped
    @MainActor static var text: NSColor { drawsChromeMaterial ? BrowserMaterial.current.onSurface.nsColor : Palette.textPrimary } // theme-scoped
    @MainActor static var secondaryText: NSColor { drawsChromeMaterial ? BrowserMaterial.current.onSurfaceSubtle.nsColor : Palette.textSecondary } // theme-scoped
    @MainActor static var hover: NSColor { drawsChromeMaterial ? BrowserMaterial.current.toolbarInkDropHover.nsColor : Palette.hoverFill } // theme-scoped
    @MainActor static var pressed: NSColor { drawsChromeMaterial ? BrowserMaterial.current.toolbarInkDropRipple.nsColor : Palette.pressedFill } // theme-scoped
    @MainActor static var focusRing: NSColor { drawsChromeMaterial ? BrowserMaterial.current.focusRing.nsColor : Palette.focusRing } // theme-scoped
    static var danger: NSColor { Palette.danger } // theme-scoped

    /// The pack icon for SF Symbol `name` (else the symbol), `size` points square (the menu icon box by default).
    static func symbol(_ name: String, size: CGFloat? = nil) -> NSImage? {
        NSImage.icon(symbol: name, size: size ?? iconSize)
    }

    /// A label whose `color` is read inside its theme scope on every theme
    /// change (`ThemedLabel`), so pass a style color, not a resolved one.
    static func label(_ text: String = "", font: NSFont, color: @escaping @autoclosure () -> NSColor, wraps: Bool = false) -> ThemedLabel {
        let label = wraps ? ThemedLabel(wrappingLabelWithString: text) : ThemedLabel(labelWithString: text)
        label.font = font
        label.themeColor = color
        label.translatesAutoresizingMaskIntoConstraints = false
        if !wraps { label.lineBreakMode = .byTruncatingTail }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }
}
