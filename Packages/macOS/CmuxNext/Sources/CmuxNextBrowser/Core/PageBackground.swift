import AppKit
import CmuxNextDesign

/// The page area of a tab shows the Ghostty theme background
/// (`Palette.pageBackground`) only before its first real page (a new tab,
/// loading); after it, a page without a background of its own is white
/// (the web default), after the document has painted. Chromium starts on
/// `CefBrowserSettings.background_color` and switches per tab with
/// `cmux_browser_set_background_color` (fork API 12, which also paints it
/// in Chromium's contents view, so it survives tab moves and popups).
/// A tab on the New Tab or blank page is transparent in both engines
/// (Lawrence 2026-10-10): WebKit draws no background there, and Chromium's
/// page, which cannot be transparent, is masked out (`CEFTab.applyOcclusion`),
/// so the window's backdrop shows.
nonisolated enum PageBackground {
    /// A URL whose document keeps the theme color in WebKit: nothing, or
    /// the page of a new tab.
    static func isBlank(_ url: URL?) -> Bool {
        guard let url else { return true }
        return url.absoluteString.isEmpty || BrowserNewTabPage.isNewTabPage(url)
    }

    /// WebKit: whether a new page starts on the theme color: only a tab
    /// cmux opens (a new tab, before its first paint). A page a page opened
    /// (a popup, target=_blank) takes WebKit's default at once. Chromium
    /// does the same (`CEFTab.pastFirstRealPage`).
    static func startsWithTheme(openedByPage: Bool) -> Bool { !openedByPage }

    /// Chromium's white default, 0xAARRGGBB.
    static let engineDefaultARGB: UInt32 = 0xFFFF_FFFF

    /// The canvas Chromium paints under a document with no background of its own whose color scheme is dark (Blink's
    /// dark base background, rgb(18, 18, 18), over a white page base); `backdropScript` answers `"dark"` for it.
    static let chromiumDarkCanvasARGB: UInt32 = 0xFF12_1212
    /// WebKit's canvas for the same document (the dark system control background, rgb(30, 30, 30)).
    static let webKitDarkCanvasARGB: UInt32 = 0xFF1E_1E1E

    /// A script expression, true when the document's canvas is dark: the root's used color scheme (its `color-scheme`,
    /// else the `color-scheme` meta) allows dark, and either allows no light or the page prefers dark. Both engines' page
    /// background reads use it for a document with no background of its own.
    static let usesDarkCanvasScript = """
    (() => {
      let scheme = getComputedStyle(document.documentElement).colorScheme || 'normal';
      if (scheme === 'normal') scheme = document.querySelector('meta[name="color-scheme" i]')?.content || 'normal';
      const words = scheme.toLowerCase().replaceAll(',', ' ').split(' ');
      if (!words.includes('dark')) return false;
      return !words.includes('light') || matchMedia('(prefers-color-scheme: dark)').matches;
    })()
    """

    /// The document's background, one read for both engines (Chromium in the page's world, WebKit in an isolated one):
    /// `[r, g, b]` (0-255) for the root element's, else the body's (CSS propagates it to the canvas); `"dark"` or
    /// `"light"` when neither has one, the canvas the engine paints for the document's color scheme
    /// (`usesDarkCanvasScript`); null when the first one set is translucent (the engine's base stays, since the page
    /// paints its color over that base). A 1x1 canvas turns any CSS color syntax into sRGB bytes.
    static let backdropScript = """
    (() => {
      const canvas = document.createElement('canvas');
      canvas.width = canvas.height = 1;
      const context = canvas.getContext('2d', { willReadFrequently: true });
      for (const element of [document.documentElement, document.body]) {
        if (!element) continue;
        context.clearRect(0, 0, 1, 1);
        context.fillStyle = 'rgba(0, 0, 0, 0)';
        context.fillStyle = getComputedStyle(element).backgroundColor;
        context.fillRect(0, 0, 1, 1);
        const [r, g, b, a] = context.getImageData(0, 0, 1, 1).data;
        if (a === 0) continue;
        // Translucent: the page paints it over the engine's base, so a base of the same color would darken it.
        return a === 255 ? [r, g, b] : null;
      }
      return \(usesDarkCanvasScript) ? 'dark' : 'light';
    })()
    """

    /// `backdropScript`'s answer for a document with no background of its own: true for `"dark"`, false for `"light"`;
    /// nil for any other answer.
    static func canvasDark(from value: BrowserJSValue) -> Bool? {
        guard case .string(let canvas) = value else { return nil }
        return canvas == "dark" ? true : canvas == "light" ? false : nil
    }

    /// Reads both the document's page backdrop (`backdropScript` semantics, index 0) and the website's top chrome color
    /// (index 1) in one evaluation. Top-edge composited color wins when uniform across the top edge (matching full-bleed
    /// navbars and pages seamlessly), then matching `<meta name="theme-color">`, then `html`/`body` background, then canvas.
    static func appearanceScript(darkCanvas: (Int, Int, Int) = (18, 18, 18)) -> String {
        """
        (() => {
          const canvas = document.createElement('canvas');
          canvas.width = canvas.height = 1;
          const ctx = canvas.getContext('2d', { willReadFrequently: true });
          const parse = (css) => {
            if (!css || css === 'transparent' || css === 'rgba(0, 0, 0, 0)') return null;
            ctx.clearRect(0, 0, 1, 1);
            ctx.fillStyle = 'rgba(0, 0, 0, 0)';
            ctx.fillStyle = css;
            ctx.fillRect(0, 0, 1, 1);
            const d = ctx.getImageData(0, 0, 1, 1).data;
            return d[3] > 0 ? [d[0], d[1], d[2], d[3]] : null;
          };
          const darkCanvas = \(usesDarkCanvasScript);
          const baseCanvas = darkCanvas ? [\(darkCanvas.0), \(darkCanvas.1), \(darkCanvas.2)] : [255, 255, 255];
          let bg = darkCanvas ? 'dark' : 'light';
          let docRGB = baseCanvas;
          for (const el of [document.documentElement, document.body]) {
            if (!el) continue;
            const c = parse(getComputedStyle(el).backgroundColor);
            if (!c) continue;
            bg = c[3] === 255 ? [c[0], c[1], c[2]] : null;
            if (c[3] === 255) {
              docRGB = [c[0], c[1], c[2]];
            } else {
              const a = c[3] / 255;
              docRGB = [
                Math.round(baseCanvas[0] * (1 - a) + c[0] * a),
                Math.round(baseCanvas[1] * (1 - a) + c[1] * a),
                Math.round(baseCanvas[2] * (1 - a) + c[2] * a),
              ];
            }
            break;
          }
          const sampleRow = (y) => {
            const w = window.innerWidth || 0;
            if (w < 60 || !document.elementsFromPoint) return null;
            const xs = [12, Math.floor(w * 0.2), Math.floor(w * 0.5), Math.floor(w * 0.8), Math.max(12, w - 12)];
            const samples = [];
            for (const x of xs) {
              const els = document.elementsFromPoint(x, y);
              let rgb = docRGB.slice();
              let blocked = false;
              for (let i = els.length - 1; i >= 0; i--) {
                const el = els[i];
                if (el === document.documentElement || el === document.body) continue;
                const cs = getComputedStyle(el);
                if (cs.visibility === 'hidden' || parseFloat(cs.opacity) <= 0.01) continue;
                const tag = el.tagName;
                if (tag === 'IMG' || tag === 'VIDEO' || tag === 'CANVAS' || tag === 'PICTURE') { blocked = true; break; }
                if (cs.backgroundImage && cs.backgroundImage !== 'none') { blocked = true; break; }
                const c = parse(cs.backgroundColor);
                if (!c) continue;
                const op = parseFloat(cs.opacity);
                const a = (c[3] / 255) * Math.min(1, Number.isFinite(op) ? op : 1);
                if (a >= 0.995) {
                  rgb = [c[0], c[1], c[2]];
                } else if (a > 0) {
                  rgb = [
                    Math.round(rgb[0] * (1 - a) + c[0] * a),
                    Math.round(rgb[1] * (1 - a) + c[1] * a),
                    Math.round(rgb[2] * (1 - a) + c[2] * a),
                  ];
                }
              }
              samples.push(blocked ? null : rgb);
            }
            const valid = samples.filter(Boolean);
            if (valid.length < 4) return null;
            const near = (a, b) => a && b && Math.abs(a[0] - b[0]) <= 3 && Math.abs(a[1] - b[1]) <= 3 && Math.abs(a[2] - b[2]) <= 3;
            const anchor = samples[2] || samples[3] || samples[1];
            if (!anchor) return null;
            const matching = valid.filter((s) => near(s, anchor)).length;
            return matching >= 4 ? anchor : null;
          };
          const metaTheme = () => {
            for (const m of document.querySelectorAll('meta[name="theme-color" i]')) {
              const media = m.getAttribute('media');
              if (media && !matchMedia(media).matches) continue;
              const c = parse(m.content);
              if (c && c[3] >= 245) return [c[0], c[1], c[2]];
            }
            return null;
          };
          const bodyEmpty = !document.body || (document.body.childElementCount === 0 && (document.body.textContent || '').trim().length === 0);
          const chrome = bodyEmpty ? null : (sampleRow(1) || sampleRow(4) || metaTheme() || docRGB);
          const hasViewport = !bodyEmpty && (window.innerWidth || 0) >= 60;
          return [bg, chrome, hasViewport];
        })()
        """
    }

    struct ParsedAppearance: Equatable, Sendable {
        var backdrop: UInt32?
        var canvasDark: Bool?
        var chrome: UInt32?
        var isNullBackdrop: Bool
        var hasViewport: Bool = true
    }

    static func rgbARGB(from value: BrowserJSValue) -> UInt32? {
        guard case .array(let parts) = value, parts.count == 3 else { return nil }
        var argb: UInt32 = 0xFF00_0000
        for (index, part) in parts.enumerated() {
            guard case .number(let number) = part, number.isFinite else { return nil }
            argb |= UInt32(min(max(number.rounded(), 0), 255)) << (16 - 8 * UInt32(index))
        }
        return argb
    }

    /// Parses `[bg, chrome, hasViewport]`, `[bg, chrome]` from `appearanceScript`, or a legacy `backdropScript` answer.
    static func parseAppearance(from value: BrowserJSValue, darkCanvasARGB: UInt32) -> ParsedAppearance {
        // Older callers return the document background directly as `[r, g, b]`.
        // Check that shape before the newer `[background, chrome, hasViewport]`
        // tuple, otherwise the first two channel values are mistaken for the
        // tuple's background and chrome values and the page remains on the pane
        // ground after its first paint.
        if let legacyBackground = rgbARGB(from: value) {
            let dark = canvasDark(from: value)
            return ParsedAppearance(backdrop: legacyBackground, canvasDark: dark, chrome: legacyBackground,
                                    isNullBackdrop: false, hasViewport: true)
        }
        if case .array(let pair) = value, pair.count >= 2 {
            let bgVal = pair[0]
            let bg = rgbARGB(from: bgVal)
            let dark = canvasDark(from: bgVal)
            let chrome = pair[1] == .null ? nil : (rgbARGB(from: pair[1]) ?? bg ?? dark.map { $0 ? darkCanvasARGB : engineDefaultARGB })
            let hasViewport: Bool
            if pair.count >= 3, case .bool(let flag) = pair[2] { hasViewport = flag } else { hasViewport = true }
            return ParsedAppearance(backdrop: bg, canvasDark: dark, chrome: chrome, isNullBackdrop: bgVal == .null, hasViewport: hasViewport)
        }
        let bg = rgbARGB(from: value)
        let dark = canvasDark(from: value)
        let chrome = bg ?? dark.map { $0 ? darkCanvasARGB : engineDefaultARGB }
        return ParsedAppearance(backdrop: bg, canvasDark: dark, chrome: chrome, isNullBackdrop: value == .null, hasViewport: true)
    }

    /// The ground a closing page pane shows (CLOSE GROUND FIX, review of #37344): the color its page area paints, one
    /// rule for both engines. Nil (the chrome's own ground) when the tab shows no real page; while a committed document
    /// has not settled, the engine's loading base (nil where the engine paints none, WebKit's hold, so the chrome's
    /// ground shows as it does in the page area); then the document's own background, else the engine's canvas
    /// (`canvas`: white, or dark under a dark color scheme), never the window's color.
    static func closingGroundARGB(realPage: Bool, settled: Bool, loading: UInt32?, document: UInt32?,
                                  canvas: UInt32) -> UInt32? {
        guard realPage else { return nil }
        guard settled else { return loading }
        return document ?? canvas
    }

    /// Opaque 0xAARRGGBB as an sRGB color.
    static func cgColor(_ argb: UInt32) -> CGColor {
        func channel(_ shift: UInt32) -> CGFloat { CGFloat((argb >> shift) & 0xFF) / 255 }
        return CGColor(srgbRed: channel(16), green: channel(8), blue: channel(0), alpha: 1)
    }

    /// The Chromium page background, in the order the page's own paint takes
    /// it over: the theme color until the tab's first real page, the theme
    /// color again while a committed document has not painted
    /// (`CEFTab+LoadingBackground`), then the document's own background, then
    /// Chromium's white.
    ///
    /// - Parameters:
    ///   - pastFirstRealPage: The tab showed a real page (`CEFTab.pastFirstRealPage`).
    ///   - documentSettled: The committed document's load ended, so it owns the page area.
    ///   - document: The document's own background once read (`CEFTab+ResizeBackdrop`); nil for white.
    ///   - newTab: The theme color of the New Tab surface.
    ///   - loading: The theme color behind a committed page that has not painted.
    static func chromiumARGB(pastFirstRealPage: Bool, documentSettled: Bool, document: UInt32?,
                             newTab: UInt32, loading: UInt32) -> UInt32 {
        guard pastFirstRealPage else { return newTab }
        guard documentSettled else { return loading }
        return document ?? engineDefaultARGB
    }

    /// The page area shows the pane's ground where the document draws nothing (fork API 17's see-through switch):
    /// a see-through cmux page, or a tab whose document has not painted yet, from the browser's creation on, so the
    /// tab goes ground, then page, in one change.
    ///
    /// Before the first real page the page window is a hole (`CEFTab.applyOcclusion`) and Chromium's own page was
    /// left opaque, painted the theme color. The commit closed the hole in the same turn that first sent the
    /// see-through switch, and the switch reaches Chromium's compositor a frame or more later, so for that frame the
    /// pane showed Chromium's last opaque frame: ground, the flat theme color, ground again, then the page (Leo,
    /// 2026-11-22: "it has the transparent background. then it draws some asinine nonsense idk opaque layer for a
    /// nasty flicker. THEN loads the web page"; 1 frame of #1d1d2d at the commit on 5 of 10 cold loads). The
    /// page is see-through from its creation instead, so nothing opaque is behind the hole when it closes.
    ///
    /// - Parameters:
    ///   - pageSeeThrough: A cmux page that is see-through for good (`CEFTab.pageSeeThrough`).
    ///   - pastFirstRealPage: The tab showed a real page (`CEFTab.pastFirstRealPage`).
    ///   - documentSettled: The committed document painted, or its load ended (`CEFTab.documentSettled`).
    ///   - seeThroughFork: The fork has the see-through switch (API 17); without it a page cannot be see-through.
    static func showsPaneGround(pageSeeThrough: Bool, pastFirstRealPage: Bool, documentSettled: Bool,
                                seeThroughFork: Bool) -> Bool {
        if pageSeeThrough { return true }
        guard seeThroughFork else { return false }
        return !(pastFirstRealPage && documentSettled)
    }

    /// True when a committed document is a real page (not blank, not the
    /// New Tab page).
    static func isRealPage(_ url: URL?) -> Bool { !isBlank(url) }

    /// `Palette.pageBackground` of `view`'s theme scope (its room,
    /// workspace or terminal theme) as opaque 0xAARRGGBB, the form
    /// `CefBrowserSettings.background_color` takes.
    @MainActor static func themeARGB(in view: NSView, surface: SurfaceKind? = nil) -> UInt32 {
        argb(view.performWithTheme {
            if let surface, let override = Palette.surfaceOverride(surface) { return override.withAlphaComponent(1) }
            return Palette.pageBackground
        })
    }

    /// The app theme's (Ghostty config) page background: Chromium's
    /// process default for a browser before it joins a scoped view.
    @MainActor static var appThemeARGB: UInt32 {
        argb(ThemeScope.app.perform { Palette.pageBackground })
    }

    static func argb(_ color: NSColor) -> UInt32 {
        let color = color.usingColorSpace(.sRGB) ?? .black
        func byte(_ value: CGFloat) -> UInt32 { UInt32((min(max(value, 0), 1) * 255).rounded()) }
        return 0xFF00_0000 | byte(color.redComponent) << 16 | byte(color.greenComponent) << 8 | byte(color.blueComponent)
    }
}
