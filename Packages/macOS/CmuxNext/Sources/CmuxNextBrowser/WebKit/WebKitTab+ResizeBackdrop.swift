public import AppKit
import CmuxNextDesign
import WebKit

/// A resize gap in the page's own color, the WebKit half of `CEFTab+ResizeBackdrop` (#36520). When a WebKit page's pane
/// changes size its web view takes the new frame in the same frame (`WebKitPageContainer+PaneMotion`) and WebKit draws the
/// new size some frames later; until then the web view's own layer background shows beside the last frame. WebKit paints
/// that layer white, or the dark control color in a dark appearance, so a dark page showed a light gap: the layer takes the
/// document's background instead, read when it finishes loading and when a key resize starts. At rest the page covers it.
///
/// macOS has no public switch for that color: this calls WebKit's `_setBackgroundColor:` SPI, checked first; without it the
/// web view keeps WebKit's default. It colors only the view's own layer, never the document's base, so a page with no
/// background of its own looks as before. While the loading background holds (`WebKitTab+LoadingBackground`) WebKit paints
/// that layer clear whatever this color is.
extension WebKitTab {
    // crash-allow: a string selector traps only when sent unanswered; every send below checks responds(to:) first and skips it on a WebKit without the setter (as WebKitGestureFreeEvaluation).
    private static var setBackgroundColor: Selector { NSSelectorFromString("_setBackgroundColor:") }

    /// The document's background read (`PageBackground.backdropScript`, as Chromium's): `[r, g, b]` for its own,
    /// `"dark"` or `"light"` for none (the web view keeps WebKit's own default then, which is the page's canvas, so the
    /// gap keeps it), null when translucent.
    static let pageBackdropScript = PageBackground.backdropScript
    static let pageAppearanceScript = PageBackground.appearanceScript(darkCanvas: (30, 30, 30))

    /// Reads the document's background and top chrome color (in the isolated world: a page cannot patch what it reads)
    /// and gives them to the web view and toolbar: when the document loads, when a key resize starts and when the appearance changes.
    func samplePageBackdrop() {
        guard !isClosed, !PageBackground.isBlank(webView.url) else { return }
        let document = pageBackdropDocument
        Task { [weak self] in
            guard let value = try? await self?.evaluate(Self.pageAppearanceScript, world: .isolated, gesture: .cmux) else { return }
            // A navigation since the read: the next document reads its own.
            guard let self, document == self.pageBackdropDocument, !self.isClosed else { return }
            let parsed = PageBackground.parseAppearance(from: value, darkCanvasARGB: PageBackground.webKitDarkCanvasARGB)
            self.applySampledPageChrome(parsed.chrome, hasViewport: parsed.hasViewport)
            self.pageCanvasDark = parsed.canvasDark ?? false
            self.pageBackdropAnswered = document
            self.applyPageBackdrop(parsed.backdrop)
        }
    }

    var resolvedChromeIsDark: Bool {
        if let appearance = webView.appearance {
            return appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        }
        return container.performWithTheme { container.themeTokens.isDark }
    }

    public func seedPageChromeARGB(_ argb: UInt32) {
        if pageChromeARGB != argb { pageChromeARGB = argb }
    }

    func applySampledPageChrome(_ chrome: UInt32?, hasViewport: Bool) {
        let url = webView.url ?? state.url
        let dark = resolvedChromeIsDark
        if hasViewport {
            if let chrome {
                if pageChromeARGB != chrome { pageChromeARGB = chrome }
                if let url { siteChromeColors?.record(chrome, for: url, profile: profileID, dark: dark) }
                pageChromeSampledWhileVisible = true
            }
        } else if pageChromeARGB == nil {
            let fallback = url.flatMap { siteChromeColors?.color(for: $0, profile: profileID, dark: dark) } ?? chrome
            if let fallback { pageChromeARGB = fallback }
        }
    }

    /// A new document committed: its color is unknown until it loads, so WebKit's default applies again (a page must
    /// never show the previous page's color).
    func resetPageBackdrop() {
        pageBackdropDocument += 1
        pageCanvasDark = false
        pageChromeSampledWhileVisible = false
        if PageBackground.isBlank(webView.url) {
            if pageChromeARGB != nil { pageChromeARGB = nil }
        } else if let url = webView.url,
                  let cached = siteChromeColors?.color(for: url, profile: profileID, dark: resolvedChromeIsDark),
                  cached != pageChromeARGB {
            pageChromeARGB = cached
        }
        applyPageBackdrop(nil)
    }

    /// `argb` (nil: WebKit's default, also for a translucent document background) as the web view's own background.
    private func applyPageBackdrop(_ argb: UInt32?) {
        guard argb != pageBackdropARGB, webView.responds(to: Self.setBackgroundColor) else { return }
        pageBackdropARGB = argb
        webView.perform(Self.setBackgroundColor, with: argb.map(Self.pageColor))
    }

    /// The ground the page's pane shows when it closes (CLOSE MOTION 2 case 3, CLOSE GROUND FIX): what the page area
    /// paints, by the rule Chromium's tab uses (`PageBackground.closingGroundARGB`). No real page, or the loading hold
    /// (WebKit draws no background, so the chrome shows), or no read answered yet for this document: nil, the chrome's
    /// ground. Then the document's background as read, else WebKit's canvas (white, dark under a dark color scheme),
    /// never the window's color.
    public var pageGround: CGColor? {
        PageBackground.closingGroundARGB(
            realPage: !PageBackground.isBlank(webView.url),
            settled: !pageBaseHold.isScheduled && pageBackdropAnswered == pageBackdropDocument, loading: nil,
            document: pageBackdropARGB,
            canvas: pageCanvasDark ? PageBackground.webKitDarkCanvasARGB : PageBackground.engineDefaultARGB
        ).map(PageBackground.cgColor)
    }

    /// Opaque 0xAARRGGBB as an sRGB color.
    nonisolated static func pageColor(_ argb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((argb >> 16) & 0xFF) / 255, green: CGFloat((argb >> 8) & 0xFF) / 255,
                blue: CGFloat(argb & 0xFF) / 255, alpha: 1)
    }
}
