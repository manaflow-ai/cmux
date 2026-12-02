import AppKit
import CmuxNextDesign

/// The toolbar band in Chrome's look (``OmnibarStyle/drawsChromeMaterial``, the standard flat omnibar): Chrome's
/// toolbar colour (`kColorToolbar`, #FFFFFF / #3C3C3C from ``BrowserMaterial``) and Chrome's 1 pt line between the
/// toolbar and the page (`kColorToolbarContentAreaSeparator`, measured #E1E3E1 / #444746 on Chrome 156:
/// .cmux-scratch/chrome-parity/ANSWERS.md section 7). The line is a layer on the page edge of the last band (the
/// bookmarks bar when it shows, else the toolbar, as Chrome draws it at the top of the content), so the page, the
/// bars and every layout that anchors to `separator` keep their frames. A theme that paints the band itself
/// (`appearance.surfaces.browserChrome`) and other looks keep the theme's band and no line (Lawrence 2026-10-16).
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

    /// Shows or hides Chrome's line; call after the bands' colours change. Read inside the view's theme scope. A hidden
    /// toolbar hides its layers with it, so the line stays in place for its next show.
    func applyChromeContentSeparator() {
        guard OmnibarStyle.drawsChromeMaterial, Palette.surfaceOverride(.browserChrome) == nil else {
            chromeSeparatorLayer?.removeFromSuperlayer()
            return
        }
        let line = chromeSeparatorLayer ?? CALayer()
        line.actions = ["frame": NSNull(), "position": NSNull(), "bounds": NSNull(), "backgroundColor": NSNull()]
        chromeSeparatorLayer = line
        line.backgroundColor = Self.contentSeparator(dark: BrowserMaterial.current.dark).cgColor
        placeChromeContentSeparator(adding: true)
    }

    /// The line on the page edge of the last band; `layout()` calls it after each resize or bookmarks bar change.
    /// `adding` puts a removed line back (only ``applyChromeContentSeparator()`` decides it shows).
    func placeChromeContentSeparator(adding: Bool = false) {
        guard let line = chromeSeparatorLayer, adding || line.superlayer != nil else { return }
        let band: NSView = !accessoryBar.isHidden && accessoryHeight > 0 ? accessoryBar : toolbar
        guard let host = band.layer else { return }
        if line.superlayer !== host { host.addSublayer(line) }
        let thickness: CGFloat = 1 // Chrome's 1 pt
        let bounds = band.bounds
        // The page edge: the bottom in a top toolbar (AppKit's y grows up unless flipped), the top in a bottom one.
        // The margin away from that edge stretches, so a band that grows from 0 in an animation keeps the line on it.
        let atBottom = (toolbarPosition == .top) != band.isFlipped
        line.autoresizingMask = atBottom ? [.layerWidthSizable, .layerMaxYMargin] : [.layerWidthSizable, .layerMinYMargin]
        line.frame = CGRect(x: 0, y: atBottom ? 0 : bounds.height - thickness, width: bounds.width, height: thickness)
    }
}
