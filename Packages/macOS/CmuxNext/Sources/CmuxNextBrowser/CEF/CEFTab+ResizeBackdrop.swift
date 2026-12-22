public import AppKit
import CmuxNextDesign

/// A resize gap in the page's own color. When a Chromium page's window or
/// pane changes size, Chromium's frame at the new size arrives some frames
/// later; until then the page window shows its last frame, anchored top-left
/// (Chromium's flipped layer tree), and a gap to its right or below it. That
/// gap is Chromium's page background where its compositor already drew the
/// new size, and the host view under the page window where it did not. Both
/// take the page's own background (`pageBackdropARGB`), sampled from the
/// document when it loads and again when a live resize starts, so the gap
/// reads as more page instead of white or the window backdrop.
extension CEFTab {
    /// The document's background read (`PageBackground.backdropScript`): `[r, g, b]` for its own, `"dark"` or
    /// `"light"` for none (Chromium paints its canvas then, so its page base stays white), null when translucent.
    static let pageBackdropScript = PageBackground.backdropScript
    /// Reads both backdrop and website top chrome color in one renderer round trip.
    static let pageAppearanceScript = PageBackground.appearanceScript(darkCanvas: (18, 18, 18))

    /// `pageAppearanceScript` once the page has the color scheme it was just sent (`dark`): the scheme reaches the
    /// renderer on its own channel, so the read first waits (bounded) until the page's media query agrees, then one
    /// animation frame (bounded), so a page that restyles from its own `change` listener has done so.
    static func pageBackdropScript(afterScheme dark: Bool) -> String {
        """
        (async () => {
          const query = matchMedia('(prefers-color-scheme: dark)');
          for (let wait = 0; wait < 30 && query.matches !== \(dark); wait++) await new Promise(done => setTimeout(done, 16));
          await new Promise(done => { requestAnimationFrame(() => done()); setTimeout(done, 100); });
          return \(pageAppearanceScript);
        })()
        """
    }

    /// `[r, g, b]` from `pageBackdropScript` as opaque 0xAARRGGBB; nil for
    /// anything else.
    nonisolated static func backdropARGB(from value: BrowserJSValue) -> UInt32? {
        PageBackground.rgbARGB(from: value)
    }

    /// The page's background color for the host view, nil when the gap
    /// keeps the pane ground: before the first real page (the New Tab page
    /// is a hole that shows the window backdrop).
    /// A document that has not settled yet takes the loading base, so the gap
    /// matches the page area (`CEFTab+LoadingBackground`).
    /// The same rule as a closing pane's ground (`PageBackground.closingGroundARGB`).
    var pageBackdropColor: CGColor? {
        let loading = loadingBaseARGB
        return PageBackground.closingGroundARGB(realPage: pastFirstRealPage, settled: loading == nil, loading: loading,
                                                document: pageBackdropARGB,
                                                canvas: pageCanvasDark ? PageBackground.chromiumDarkCanvasARGB : PageBackground.engineDefaultARGB)
            .map(PageBackground.cgColor)
    }

    /// The ground the page's pane shows when it closes (CLOSE MOTION 2 case 3): the page's own background, as its host
    /// view fills a resize gap with it, so the page's color stays where the page was instead of the window's; nil (the
    /// chrome's ground) before the first real page, under a see-through cmux page and under a document that has not
    /// painted, each of which shows the pane under it (``showsPaneGround``).
    public var pageGround: CGColor? { showsPaneGround ? nil : pageBackdropColor }

    /// Reads the document's background (after a load, when a live resize
    /// starts, and when the page hears a new color scheme) and applies it to
    /// Chromium's page background and the host view. `keepsColorWithoutAnswer`:
    /// an answer that is no color leaves the color read before. `resendsBackground`: once the answer is in, the page's
    /// color and switch are sent again even when unchanged (``colorSchemeWasSent(dark:)``).
    func samplePageBackdrop(script: String = CEFTab.pageAppearanceScript, keepsColorWithoutAnswer: Bool = false,
                            resendsBackground: Bool = false) {
        guard pastFirstRealPage, browserID != nil, !isClosed else { return }
        let document = pageBackdropDocument
        pageChromeSampling.samplingInFlight = true
        Task { [weak self] in
            defer { self?.pageChromeSampling.samplingInFlight = false }
            let value = try? await self?.evaluate(script, world: .page, gesture: .cmux)
            // A navigation since the read: the next document samples its own.
            guard let self, document == self.pageBackdropDocument, !self.isClosed else { return }
            if let value { self.takeSampledBackdrop(value, keepsColorWithoutAnswer: keepsColorWithoutAnswer) }
            if resendsBackground, let browser = self.browserID { self.applyPageBackground(to: browser) }
        }
    }

    /// Applies one answer of a background read (`samplePageBackdrop`): the website chrome color, and the page's own
    /// background when it changed.
    private func takeSampledBackdrop(_ value: BrowserJSValue, keepsColorWithoutAnswer: Bool) {
        let parsed = PageBackground.parseAppearance(from: value, darkCanvasARGB: PageBackground.chromiumDarkCanvasARGB)
        let argb = parsed.backdrop
        let canvasDark = parsed.canvasDark
        // A scheme re-read keeps the color read before when the answer is none the script gives (a promise the
        // path did not await); null (a translucent background) is an answer.
        if keepsColorWithoutAnswer, argb == nil, canvasDark == nil, !parsed.isNullBackdrop { return }
        applySampledPageChrome(parsed.chrome, hasViewport: parsed.hasViewport)
        guard argb != pageBackdropARGB || (canvasDark ?? false) != pageCanvasDark else { return }
        pageBackdropARGB = argb
        pageCanvasDark = canvasDark ?? false
        applyPageBackground()
    }

    /// Resolved dark-appearance flag matching `BrowserChromeView`'s theme scope for `SiteChromeColors` keying.
    var resolvedChromeIsDark: Bool {
        switch colorScheme {
        case .dark: return true
        case .light: return false
        case .system:
            if let sent = sentColorScheme { return sent == "dark" }
            return container.performWithTheme { container.themeTokens.isDark }
        }
    }

    /// Seeds a carried-over website chrome color without marking the current document as freshly sampled.
    public func seedPageChromeARGB(_ argb: UInt32) {
        pageChromeSampling.origin = PageBackground.originKey(for: committedURL ?? state.url)
        if pageChromeARGB != argb { pageChromeARGB = argb }
    }

    /// Applies a live sampled header color from `appearanceScript` for this tab's rendered document.
    func applySampledPageChrome(_ chrome: UInt32?, hasViewport: Bool) {
        let next = pageChromeSampling.apply(chrome, hasViewport: hasViewport, url: committedURL ?? state.url, current: pageChromeARGB) {
            siteChromeColors?.record($0, for: $1, profile: profileID, dark: resolvedChromeIsDark)
        }
        if pageChromeARGB != next { pageChromeARGB = next }
    }

    /// The page was just sent a new `prefers-color-scheme` (`CEFColorScheme.apply`, a theme or appearance change): a
    /// page that follows it changes its own background, which a closing pane and a resize gap must show (CLOSE GROUND
    /// FIX: it was read only at load end and at a live resize start). A document that has not settled reads its color
    /// when it does; when that read is already in flight it may answer with the color from before the scheme, so one
    /// more read follows it.
    ///
    /// Chromium drops the page background cmux set (`browserSetBackgroundColor`) when the page takes a new color
    /// scheme, and cmux's memo still said it was sent: a page with no background of its own then showed the pane's
    /// dark ground under its black text after an appearance change, in the light theme too, until a reload sent the
    /// color again (Aziz, 2026-12-21; the page kept drawing). So once the page has the scheme, its color and switch go
    /// again whatever the memo says (`resendsBackground`), as the see-through switch does after events that reset it
    /// (`SeeThroughReassert`).
    func colorSchemeWasSent(dark: Bool) {
        guard documentSettled else {
            if pageBackdropReading == pageBackdropDocument { pageBackdropReReadOwed = true }
            return
        }
        samplePageBackdrop(script: Self.pageBackdropScript(afterScheme: dark), keepsColorWithoutAnswer: true, resendsBackground: true)
    }

    /// A new document committed: its background is unknown until it loads, so
    /// the loading base applies again (a page without a background of its own
    /// must never show the previous page's color).
    func resetPageBackdrop(for url: URL? = nil, clearsChrome: Bool = false) {
        pageBackdropDocument += 1
        let settled = documentSettled
        documentSettled = false
        pageCanvasDark = false
        let nextChrome = pageChromeSampling.reset(for: url, clears: clearsChrome, current: pageChromeARGB)
        if pageChromeARGB != nextChrome { pageChromeARGB = nextChrome }
        guard pageBackdropARGB != nil || settled else { return }
        pageBackdropARGB = nil
        applyPageBackground()
    }
}
