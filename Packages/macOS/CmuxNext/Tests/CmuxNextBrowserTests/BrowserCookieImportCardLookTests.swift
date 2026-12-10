import AppKit
@testable import CmuxNextBrowser
@testable import CmuxNextDesign
import Testing
import WebKit

/// The Import Cookies card at the bottom of a browser page. It floats on the window's overlay host,
/// above every pane, so it is drawn natively like every other toast and dialog.
///
/// Lawrence, 2026-12-01, on a hint over a terminal: "is this a webview? if so we need to make it native
/// swift". The card drew its line and answers in a transparent WebKit page inside native glass: a web
/// overlay over native surfaces, with its own WebContent process, a wait for the page to measure itself
/// before it could show, and web type and buttons next to the native toasts. It draws them natively now.
///
/// Earlier asks it keeps: Leo, 2026-11-08: "i dont like this. 1. looks bad. 2. not glass. 3. talks about too
/// much irrelevant stuff" (one line, the toasts' glass). Lawrence, 2026-11-09: the dialog card's grammar
/// (the line in the title's weight, Never for Chrome quiet, Not now gray, Import the filled primary). Leo,
/// 2026-11-24: "with yet another kind of \"glass\"" (the window toasts' own glass).
@MainActor @Suite(.serialized) struct BrowserCookieImportCardLookTests {
    static let offer = BrowserCookieImportOffer(icons: [], title: "Import sign-ins from Google Chrome",
                                                importTitle: "Import…", notNowTitle: "Not now", neverTitle: "Never for Chrome")

    static func card(offer: BrowserCookieImportOffer = offer, width: CGFloat = 460) -> BrowserCookieImportCard {
        let card = BrowserCookieImportCard(offer: offer)
        let holder = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
        holder.addSubview(card)
        NSLayoutConstraint.activate([
            card.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            card.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            // Required, as the page's sides hold the card (`PageFloatingOverlays.pin`).
            card.widthAnchor.constraint(equalToConstant: width),
        ])
        holder.layoutSubtreeIfNeeded()
        holder.layoutSubtreeIfNeeded()  // a row that stacked in the first pass takes its height in the next
        return card
    }

    static func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    static func buttons(in card: NSView) -> [NSButton] {
        descendants(of: card).compactMap { $0 as? NSButton }.filter { !$0.isHidden }
    }

    static func button(_ title: String, in card: NSView) -> NSButton? {
        buttons(in: card).first { $0.accessibilityLabel() == title }
    }

    @Test func theCardDrawsItsLineAndAnswersNativelyWithNoWebPage() throws {
        let card = Self.card()
        #expect(!Self.descendants(of: card).contains { $0 is WKWebView }, "no web page in the card")
        let lines = Self.descendants(of: card).compactMap { ($0 as? ChromeLabel)?.stringValue }
        #expect(lines.contains("Import sign-ins from Google Chrome"))
        #expect(Self.buttons(in: card).compactMap { $0.accessibilityLabel() } == ["Never for Chrome", "Not now", "Import…"],
                "the three answers, in reading order")
    }

    @Test func anOfferWithNoNeverShowsOnlyNotNowAndImport() {
        var offer = Self.offer
        offer.neverTitle = nil
        let card = Self.card(offer: offer)
        #expect(Self.buttons(in: card).compactMap { $0.accessibilityLabel() } == ["Not now", "Import…"])
    }

    /// The card's window is never key: every answer takes the first click, as the window toasts' buttons do.
    @Test func everyAnswerTakesTheFirstClick() {
        let card = Self.card()
        for button in Self.buttons(in: card) {
            #expect(button.acceptsFirstMouse(for: nil), "\(button.accessibilityLabel() ?? "") needs a second click in a window that is not key")
        }
    }

    @Test func eachAnswerReachesTheChromeAndAClosingCardAnswersNothingMore() throws {
        let card = Self.card()
        var answers: [BrowserCookieImportChoice] = []
        card.onChoice = { answers.append($0) }
        for title in ["Never for Chrome", "Not now", "Import…"] { try #require(Self.button(title, in: card)).performClick(nil) }
        #expect(answers == [.never, .notNow, .importCookies])
        card.isDismissing = true
        try #require(Self.button("Import…", in: card)).performClick(nil)
        #expect(answers.count == 3, "a closing card answers nothing more")
    }

    /// It knows its size when made, so it shows at once at its final height: never empty, never growing. In a narrow
    /// pane, or with longer labels, the answers stack at the trailing edge instead of being cut or spilling out.
    @Test(arguments: [(460, "en"), (300, "en"), (220, "en"), (300, "de")])
    func theCardHoldsItsLineAndAnswersInsideItsGlass(_ points: Int, _ language: String) throws {
        let width = CGFloat(points)
        var offer = Self.offer
        if language == "de" {
            offer = BrowserCookieImportOffer(icons: [], title: "Anmeldungen aus Google Chrome importieren",
                                             importTitle: "Importieren…", notNowTitle: "Nicht jetzt", neverTitle: "Nie für Chrome")
        }
        do {
            let card = Self.card(offer: offer, width: width)
            #expect(card.frame.height > 0)
            let glass = try #require(card.glass)
            for button in Self.buttons(in: card) {
                let frame = button.convert(button.bounds, to: card)
                #expect(card.bounds.contains(frame), "\(button.accessibilityLabel() ?? "") inside the card at \(width) pt (\(language))")
                #expect(glass.frame.contains(frame))
                #expect(frame.width >= button.fittingSize.width - 0.5, "\(button.accessibilityLabel() ?? "") cut at \(width) pt (\(language))")
            }
            // The primary answer ends at the trailing edge, as a dialog's does (it sat at the leading edge in the
            // 2026-12-02 capture: the row stretched to the card's width).
            let primary = try #require(Self.button(offer.importTitle, in: card))
            let edge = card.bounds.maxX - BrowserCookieImportCard.padding
            #expect(abs(primary.convert(primary.bounds, to: card).maxX - edge) <= 1,
                    "\(offer.importTitle) at the trailing edge at \(width) pt (\(language))")
        }
    }

    @Test func theBrowsersIconShowsBesideTheLine() throws {
        let icon = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
        var offer = Self.offer
        offer.icons = [icon]
        let card = Self.card(offer: offer)
        let shown = Self.descendants(of: card).compactMap { $0 as? NSImageView }.first { $0.image === icon }
        #expect(shown != nil, "the browser's icon")
        #expect(Self.descendants(of: Self.card()).compactMap { $0 as? NSImageView }.allSatisfy { $0.image == nil || $0.isHidden },
                "an offer with no icon shows none")
    }

    /// Leo, 2026-11-24: "oh yeah the import from chrome popup/toast is there too...with yet another kind of
    /// \"glass\"". The card draws the window toasts' surface, made where they make theirs. Lawrence, 2026-12-02,
    /// with the card beside the terminal's dark selection hint: it drew clear glass there, because the shared
    /// helper missed the toasts' solid hover surface (``HoverSurfaceLook``, the default).
    @Test func theCardIsTheWindowToastsSurface() throws {
        let transparency = ReduceTransparency(system: { false }, changes: NotificationCenter())
        let center = CmuxToastCenter(host: CmuxToastOverlayHost(reduceTransparency: transparency))
        let card = BrowserCookieImportCard(offer: Self.offer, toastCenter: center, reduceTransparency: transparency)
        let glass = try #require(card.glass)
        let toastView = CmuxToastView(toast: CmuxToast(id: "saved", message: "Saved"), reduceTransparency: transparency,
                                      tuning: center.tuning, style: center.style)
        let toast = try #require(toastView.surface)
        #expect(toastView.hoverLook != nil, "the window toasts draw the shared hover surface by default")
        #expect(glass.edgeWidth == toast.edgeWidth, "the hover surface's edge")
        let line = try #require(card.titleLabel.themeColor?())
        #expect(line == Palette.toastText(.primary, reduceTransparency: toastView.reduceTransparency),
                "the line's color fits the ground the toasts' text fits")
        #expect(glass.tone == toast.tone, "the window toasts' tone")
        #expect(glass.glassVariant == toast.glassVariant, "the window toasts' glass (Debug Settings > Toasts)")
        #expect(glass.material == toast.material, "the window toasts' material on this Mac")
        #expect((glass.rimView != nil) == (toast.rimView != nil), "the window toasts' rim")
        // Its answers are buttons: the corner rounds from theirs, plus the card's padding (Lawrence 2026-11-15:
        // "all dialogs needs concentric padding with buttons inside").
        #expect(glass.cornerRadius == Metrics.buttonContainer(padding: BrowserCookieImportCard.padding).outerRadius)
        #expect(glass.samplesBehindWindow, "the blur (macOS 14 and 15) samples the page behind the overlay window")
    }

    @Test func theCardCastsThePopupShadow() throws {
        let card = Self.card()
        card.layout()
        let layer = try #require(card.layer)
        #expect(!layer.masksToBounds)
        #expect(layer.shadowOpacity > 0)
        #expect(layer.shadowPath != nil)
    }
}
