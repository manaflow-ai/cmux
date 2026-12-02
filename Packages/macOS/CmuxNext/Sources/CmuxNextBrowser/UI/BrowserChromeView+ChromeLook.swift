import AppKit
import CmuxNextDesign

/// The toolbar band in Chrome's look (``OmnibarStyle/drawsChromeMaterial``, the standard flat omnibar): Chrome's
/// toolbar colour (`kColorToolbar`, #FFFFFF / #3C3C3C from ``BrowserMaterial``) and Chrome's 1 pt line between the
/// toolbar and the page (`kColorToolbarContentAreaSeparator`, measured #E1E3E1 / #444746 on Chrome 156:
/// .cmux-scratch/chrome-parity/ANSWERS.md section 7). The line is a layer on the toolbar's page edge, so the page,
/// the bars under the toolbar and every layout that anchors to `separator` keep their frames. Other looks keep the
/// theme's band and no line (Lawrence 2026-10-16).
extension BrowserChromeView {
    /// Chrome's toolbar-to-page line, light and dark (not yet a ``BrowserMaterial`` id; lane B adds it).
    private static func contentSeparator(dark: Bool) -> NSColor {
        dark ? NSColor(srgbRed: 0x44 / 255, green: 0x47 / 255, blue: 0x46 / 255, alpha: 1) // colour-allow: Chrome 156 kColorToolbarContentAreaSeparator, measured (lane R)
            : NSColor(srgbRed: 0xE1 / 255, green: 0xE3 / 255, blue: 0xE1 / 255, alpha: 1) // colour-allow: Chrome 156 kColorToolbarContentAreaSeparator, measured (lane R)
    }

    /// The band's fill in Chrome's look, else nil (the theme's). Read inside the view's theme scope.
    var chromeToolbarFill: CGColor? {
        OmnibarStyle.drawsChromeMaterial ? BrowserMaterial.current.toolbar.cgColor : nil
    }

    /// Shows or hides Chrome's line under (or, with the toolbar at the bottom, over) the toolbar; call after the
    /// toolbar's colours and frame change. Read inside the view's theme scope.
    func applyChromeContentSeparator() {
        guard let band = toolbar.layer else { return }
        guard OmnibarStyle.drawsChromeMaterial, !isToolbarHidden else {
            chromeSeparatorLayer?.removeFromSuperlayer()
            return
        }
        let line = chromeSeparatorLayer ?? CALayer()
        line.actions = ["frame": NSNull(), "position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull()]
        if line.superlayer !== band { band.addSublayer(line) }
        chromeSeparatorLayer = line
        line.backgroundColor = Self.contentSeparator(dark: BrowserMaterial.current.dark).cgColor
        placeChromeContentSeparator()
    }

    /// The line's frame on the toolbar's page edge; `layout()` calls it after each resize.
    func placeChromeContentSeparator() {
        guard let line = chromeSeparatorLayer, line.superlayer != nil else { return }
        let thickness: CGFloat = 1 // Chrome's 1 pt
        let bounds = toolbar.bounds
        // The page edge: the bottom in a top toolbar (AppKit's y grows up unless flipped), the top in a bottom one.
        let atBottom = (toolbarPosition == .top) != toolbar.isFlipped
        line.frame = CGRect(x: 0, y: atBottom ? 0 : bounds.height - thickness, width: bounds.width, height: thickness)
    }
}
