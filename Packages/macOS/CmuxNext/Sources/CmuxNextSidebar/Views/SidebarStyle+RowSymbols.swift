import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The one size of every symbol on a sidebar row: a pinned row's leading pin and a hovered row's trailing controls
/// (Pin or Unpin, the menu ⋮, the close ✕, the tree's chevron, the speaker), on workspace rows, pinned rows and group
/// headers alike. https://github.com/manaflow-ai/cmux/issues/49583: "are all of these the same size icons wise… look at
/// the top left one". The leading pin drew at the rows' optical size while the hover pin and ✕ drew at
/// `smallIconSize - space2` and the ⋮ at `smallIconSize - space1`, three sizes and so three stroke weights in one row.
extension SidebarStyle {
    /// The side every row symbol's image draws at: the side the leading pin takes once its ink fills the rows' one
    /// optical square (`rowGlyphOptics`), so the hover pin is the leading pin's size and the ⋮ and ✕ beside it share
    /// that scale and that stroke (the pack draws every glyph on one 24 pt grid with one stroke width). Never past a
    /// control's square, the hit box every trailing control takes (`controlSize`), on half points so it draws crisp, and
    /// never under the pack's smallest icon (`iconFloor`), which every glyph clamps to: below it the hover controls would
    /// draw at the floor while the side said less (Ultra-compact's 11.5 pt).
    ///
    /// Derived once per look change (`SidebarStyleMemos`): it draws the pin and measures its ink, and every hover
    /// button of every row reads it when the row shows, lays out or is asked its size (21 samples under a row's unhide
    /// alone while scrolling 1,450 workspaces, sample-scroll 2026-12-07).
    @MainActor static var rowSymbolSide: CGFloat { SidebarStyleMemos.rowSymbolSide.value { derivedRowSymbolSide } }

    /// ``rowSymbolSide`` worked out from its inputs, without the memo.
    @MainActor static var derivedRowSymbolSide: CGFloat {
        let base = pinGlyphSide
        let image = NSImage.icon(.statePinned, size: base, style: .solid)
        let fitted = SidebarGlyphInk.shared.box(of: image, glyph: SidebarItemRowView.pinGlyph)
            .map { SidebarOpticalGlyph.fittedExtent($0.size) } ?? 0
        let side = fitted > 0 ? base * rowGlyphOpticalSide / fitted : base
        return min(controlSize, max(.iconFloor, (side * 2).rounded() / 2))
    }
}

extension SidebarStyle {
    /// The side a favicon's ink fills on a row (a page's, an app's, an agent's icon): the tab's favicon box
    /// (`Metrics.tabIconSize`) grown with the sidebar's text size as the glyphs are, so a row's favicon is the size the
    /// same favicon has on its horizontal tab. A pack glyph (Home's house, the Chief's crown, a pin) shows 11 of 16 of
    /// that box, as it does on a tab, so the two keep the tab bar's balance. https://github.com/manaflow-ai/cmux/issues/49583
    /// (user, 2026-11-22): "the icon sizes should be the same size as the horizontal tabs"; fitting a favicon's ink to
    /// the glyphs' optical side drew it about 1.4x smaller than on its tab.
    ///
    /// Never wider than the leading icon column (`iconColumnBox`), the one slot a pin, a symbol and a favicon share: the
    /// title starts one gap after that column, so a favicon past it eats the gap (Lawrence 2026-12-04 1:12 AM, Gmail's M
    /// 2 pt from its title). A larger text size grew the tab size twice (the text step and the column's), past the column.
    static var rowFaviconOpticalSide: CGFloat {
        let glyphInk = Metrics.densityToken("sidebarGlyphInk") ?? Metrics.tabIconSize * 11 / 16
        let tabSized = (rowGlyphOpticalSide * Metrics.tabIconSize / max(1, glyphInk) * 2).rounded() / 2
        return min(tabSized, (iconColumnBox * 2).rounded(.down) / 2)
    }
    /// ``rowGlyphOptics`` at the favicon's side. Its raster box is the tab's (grown by the tab size's share, before the
    /// column clamp), so a favicon's bitmap holds the pixels its frame draws (a margined app icon draws past its ink's
    /// square), and the bitmap never shrinks as the text size grows: the clamp scales only the drawing down.
    static var rowFaviconOptics: SidebarOpticalGlyph {
        let glyphInk = Metrics.densityToken("sidebarGlyphInk") ?? Metrics.tabIconSize * 11 / 16
        let grow = max(rowFaviconOpticalSide, Metrics.tabIconSize / max(1, glyphInk) * rowGlyphOpticalSide) / max(1, rowGlyphOpticalSide)
        // A favicon is a picture: its larger side fills the square, never past it into the title's gap.
        return SidebarOpticalGlyph(target: rowFaviconOpticalSide, box: rowGlyphOptics.box.map { ($0 * grow * 2).rounded(.up) / 2 },
                                   fit: .picture)
    }
}

extension SidebarIconButton {
    /// A row's trailing control (Pin, Unpin, ✕, the tree's chevron, the speaker): its glyph at `rowSymbolSide`, in a
    /// `controlSize` square the row frames on its center line.
    static func rowControl(icon: IconName, label: String) -> SidebarIconButton {
        SidebarIconButton(icon: icon, side: { SidebarStyle.rowSymbolSide }, label: label)
    }
}

extension OverflowButton {
    /// A row's menu ⋮ at `rowSymbolSide`, the size of the controls beside it.
    static func rowControl(label: String) -> OverflowButton {
        let button = OverflowButton(label: label)
        button.glyphSide = { SidebarStyle.rowSymbolSide }
        return button
    }
}
