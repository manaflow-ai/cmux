import AppKit
import CmuxNextDesign

/// The suggestion popup's geometry and its row colors: Chrome 156's (lane C of the Chrome parity program, owner ask
/// 2026-12-02 "pixel perfect parity with chrome ... including omnibar while typing"). The bar's own values stay in
/// `OmnibarStyle.swift` (lane B).
///
/// Chrome 156 draws the rows as a WebUI page (`kWebUIOmniboxPopup`, on by default) inside the Views frame
/// `RoundedOmniboxResultsFrame`, so the frame values come from that file and the row values from the page's CSS
/// (`chrome/browser/resources/omnibox_popup/*.css`, `ui/webui/resources/cr_components/searchbox/*.css`, tag
/// 156.0.8078.80). Each value below is Chrome's px at its 34 px location bar, scaled by ``popupScale`` so a density
/// with another bar height keeps Chrome's proportions (1 at Default, whose bar is Chrome's 34).
extension OmnibarStyle {
    // MARK: Popup

    /// Chrome 156's popup values at its 34 px location bar.
    enum ChromePopup {
        /// The location bar these values are drawn for (`kLocationBarHeight`).
        static let barHeight: CGFloat = 34
        /// `ShapeContextTokens::kOmniboxExpandedRadius` = `ShapeSysTokens::kMedium` (rounded_omnibox_results_frame.cc:237).
        static let cornerRadius: CGFloat = 16
        /// The frame's reach above the bar and past each side: `Insets::VH(5, 6)` (rounded_omnibox_results_frame.cc:321).
        static let topOutset: CGFloat = 5
        static let sideOutset: CGFloat = 6
        /// Between the bar's bottom and the first row: the cut-out section is 5 + 34 + 5 (rounded_omnibox_results_frame.cc:313).
        static let gapUnderBar: CGFloat = 5
        /// Row: 6 + the 28 px icon box + 6 (`--cr-searchbox-match-padding`, `--cr-searchbox-icon-container-size`).
        static let rowHeight: CGFloat = 40
        /// Under the last row: `.dropdownContainer` padding-bottom 10px (omnibox_popup/app.css:27).
        static let bottomPadding: CGFloat = 10
        /// A row's highlight stops 16 px before the frame's trailing edge, rounded 24 px there (CSS clamps it to half the
        /// row) and flat at the leading edge (searchbox_match.css:74).
        static let rowTrailingMargin: CGFloat = 16
        static let rowTrailingRadius: CGFloat = 24
        /// The row's leading padding, its icon box and icon, the text's leading and trailing padding, the row's trailing
        /// padding (omnibox_popup_shared_style.css:57, :103-109; searchbox_match.css:37-47; searchbox_icon.css).
        static let rowLeadingPadding: CGFloat = 16
        static let iconBox: CGFloat = 28
        static let iconSize: CGFloat = 16
        static let textLeadingPadding: CGFloat = 12
        static let textTrailingPadding: CGFloat = 8
        static let rowTrailingPadding: CGFloat = 16
        /// The selected row's focus bar: 7 px wide, radius 3, its center on the row's leading edge (`inset-inline-start:
        /// round(up, -3.5px, 1px)` = -3), so the row clips it to 4 px (searchbox_match.css:141-155).
        static let focusBarWidth: CGFloat = 7
        static let focusBarRadius: CGFloat = 3
        static let focusBarInset: CGFloat = -3
        /// The rows' text: `--omnibox-font-size` (omnibox_popup_shared_style.css:59); matched text 700.
        static let fontSize: CGFloat = 14.3
        /// The popup's shadow, `--omnibox-webui-shadow` (omnibox_popup_shared_style.css:88-98): two CSS shadows; a
        /// CSS blur of b is a layer shadow radius of b / 2.
        static let keyShadow = (offset: CGFloat(0), blur: CGFloat(12), alpha: CGFloat(0.08))
        static let ambientShadow = (offset: CGFloat(12), blur: CGFloat(16), alpha: CGFloat(0.18))
    }

    /// Chrome's px to this density's points: the bar's height over Chrome's 34.
    static var popupScale: CGFloat { barHeight / ChromePopup.barHeight }
    /// `value` (Chrome px) at this density, on half points: a fractional outset or row would blur every edge and
    /// keep the frame off the bar's own whole-point edges. Exactly Chrome's px at Default (scale 1).
    static func popup(_ value: CGFloat) -> CGFloat { (value * popupScale * 2).rounded() / 2 }

    /// The frame's corners: 16, all four (the bar shows through a cut-out in its top part).
    static var cardCornerRadius: CGFloat { popup(ChromePopup.cornerRadius) }
    /// How far the frame reaches above `bar`: Chrome's 5, in every pane (the frame never reaches up to the tabs). The
    /// bar stays the anchor: the frame's top part is drawn around it with the bar showing through. A bar with less room
    /// above it in its window (a popup window's bar right under the title bar) reaches only that far, never into the
    /// title bar.
    @MainActor static func cardTopOutset(bar: NSView) -> CGFloat {
        let chrome = popup(ChromePopup.topOutset)
        guard let window = bar.window else { return chrome }
        let room = window.contentLayoutRect.maxY - bar.convert(bar.bounds, to: nil).maxY
        return max(0, min(chrome, room))
    }
    /// The frame's reach past each side of the bar: Chrome's 6.
    static var cardSideOutset: CGFloat { popup(ChromePopup.sideOutset) }
    /// Between the bar's bottom and the first row: Chrome's 5.
    static var cardGapUnderBar: CGFloat { popup(ChromePopup.gapUnderBar) }
    /// Each row: Chrome's 40, never shorter than the bar.
    static var rowHeight: CGFloat { max(popup(ChromePopup.rowHeight), barHeight) }
    /// Under the last row: Chrome's 10.
    static var cardBottomPadding: CGFloat { popup(ChromePopup.bottomPadding) }
    /// The highlight's trailing corners (flat at the leading edge): 24, which CSS clamps to half the row.
    static var rowCornerRadius: CGFloat { min(popup(ChromePopup.rowTrailingRadius), rowHeight / 2) }
    /// The highlight ends this far before the frame's trailing edge.
    static var rowTrailingMargin: CGFloat { popup(ChromePopup.rowTrailingMargin) }
    /// The row's text: 14.3 px at Default, matched text bold.
    static var rowFont: NSFont { Typography.system(size: ChromePopup.fontSize * popupScale, weight: TypeScale.regular) }
    static var rowMatchFont: NSFont { Typography.system(size: ChromePopup.fontSize * popupScale, weight: .bold) }

    // MARK: Popup colors

    // Chrome 156's default light and dark colors (chrome/browser/ui/color/omnibox_color_mixer.cc over the baseline
    // palette, chromium-156-values.md section 6), picked by the theme scope's darkness. Lane B owns the Chrome token set;
    // these move into it when it lands. The frame's own fill is the bar's card color (`cardFill`, lane B), so the bar
    // and the frame stay one surface. Read them only inside `performWithTheme` (theme-scoped).

    /// `kColorOmniboxText`: #1F1F1F / #E3E3E3.
    static var resultsText: NSColor { isDarkTheme ? chromeRGB(0xE3E3E3) : chromeRGB(0x1F1F1F) } // theme-scoped
    /// `kColorOmniboxResultsTextDimmed` (separator, description): #474747 / #C7C7C7.
    static var resultsTextDimmed: NSColor { isDarkTheme ? chromeRGB(0xC7C7C7) : chromeRGB(0x474747) } // theme-scoped
    /// `kColorOmniboxResultsUrl`: #0B57D0 / #A8C7FA.
    static var resultsURL: NSColor { isDarkTheme ? chromeRGB(0xA8C7FA) : chromeRGB(0x0B57D0) } // theme-scoped
    /// The selected row's focus bar as Chrome 156 draws it on macOS: #1967D2 / #669DF6, measured on the real browser
    /// (lane R, chrome-parity/ANSWERS.md section 1; the color mixer's `kColorSysStateFocusRing` reads #0B57D0 / #A8C7FA).
    static var resultsFocusBar: NSColor { isDarkTheme ? chromeRGB(0x669DF6) : chromeRGB(0x1967D2) } // theme-scoped
    /// `kColorOmniboxResultsIcon`: #474747 / #C7C7C7.
    static var resultsIcon: NSColor { resultsTextDimmed } // theme-scoped
    /// Hovered and selected rows: `kColorSysStateHoverOnSubtle`, Neutral10 at 0x0F / Neutral99 at 0x1A, over the frame
    /// (#F2F2F2 / #50504F over Chrome's #FFFFFF / #3C3C3C results background).
    static var rowSelectedFill: NSColor { // theme-scoped
        isDarkTheme ? chromeRGB(0xFDFCFB, alpha: 0x1A) : chromeRGB(0x1F1F1F, alpha: 0x0F)
    }
    /// The frame's shadow color, `kColorShadowBase`: Google Grey 800 in light mode, black in dark mode.
    static var popupShadowColor: NSColor { isDarkTheme ? chromeRGB(0x000000) : chromeRGB(0x3C4043) } // theme-scoped

    /// A Chrome color id's sRGB value.
    private static func chromeRGB(_ rgb: UInt32, alpha: UInt32 = 0xFF) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, // colour-allow: Chrome 156 omnibox color ids (lane B's Chrome token set replaces them)
                blue: CGFloat(rgb & 0xFF) / 255, alpha: CGFloat(alpha) / 255)
    }
}
