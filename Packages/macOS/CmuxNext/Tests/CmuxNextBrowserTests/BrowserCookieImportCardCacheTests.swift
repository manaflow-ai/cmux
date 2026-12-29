import AppKit
@testable import CmuxNextBrowser
import Testing

@MainActor
@Suite
struct BrowserCookieImportCardCacheTests {
    @Test func layoutCachesAnswerRowWidthAcrossRepeatedPasses() {
        let offer = BrowserCookieImportOffer(
            icons: [],
            title: "Import sign-ins from Google Chrome",
            importTitle: "Import…",
            notNowTitle: "Not now",
            neverTitle: "Never for Chrome"
        )
        let card = BrowserCookieImportCard(offer: offer)
        var buttonMeasures = 0
        card.measureAnswerButtonWidth = { _ in
            buttonMeasures += 1
            return 80
        }

        card.frame = NSRect(x: 0, y: 0, width: 420, height: 120)
        card.layout()
        #expect(buttonMeasures == 3)

        card.layout()
        card.layout()
        #expect(buttonMeasures == 3)

        card.frame = NSRect(x: 0, y: 0, width: 200, height: 180)
        card.layout()
        #expect(buttonMeasures == 3)
    }
}
