import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

@MainActor @Suite struct ProfileBadgeViewPaintFastPathTests {
    @Test func cachesPaintStateAcrossRepeatShowsAndRestoresLayerDrift() throws {
        let view = ProfileBadgeView(side: 20)
        let work = BrowserProfileBadge(monogram: "W", color: .blue, name: "Work")

        view.show(work)
        let blueState = try #require(view.appliedPaintState)
        #expect(view.layer?.backgroundColor == blueState.plateColor)
        #expect(view.shownText == "W")
        #expect(view.shownSymbol == nil)

        // Repeat show with identical badge keeps cached paint state.
        view.show(work)
        #expect(view.appliedPaintState == blueState)
        #expect(view.layer?.backgroundColor == blueState.plateColor)

        // External layer drift is repaired on updateLayer().
        view.layer?.backgroundColor = nil
        view.updateLayer()
        #expect(view.layer?.backgroundColor == blueState.plateColor)

        // Switching to incognito updates plate and ink cleanly.
        let incognito = BrowserProfileBadge.incognito(name: "Incognito")
        view.show(incognito)
        let incognitoState = try #require(view.appliedPaintState)
        #expect(incognitoState != blueState)
        #expect(view.layer?.backgroundColor == incognitoState.plateColor)
        #expect(view.shownSymbol == "browser.incognito")

        // Switching to neutral profile updates paint state and restores text.
        let neutral = BrowserProfileBadge(monogram: "A", color: nil, name: "Default")
        view.show(neutral)
        let neutralState = try #require(view.appliedPaintState)
        #expect(neutralState != incognitoState)
        #expect(view.layer?.backgroundColor == neutralState.plateColor)
        #expect(view.shownSymbol == nil)
        #expect(view.shownText == "A")
    }
}
