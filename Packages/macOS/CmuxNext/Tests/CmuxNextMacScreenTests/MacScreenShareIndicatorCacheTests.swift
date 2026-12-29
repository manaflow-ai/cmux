import AppKit
@testable import CmuxNextMacScreen
import CmuxNextTestSupport
import Testing

@MainActor
@Suite(.serialized, .closesItsWindows)
struct MacScreenShareIndicatorCacheTests {
    @Test func cachesMenuRebuildAcrossUnchangedUpdatesAndInvalidatesOnChange() {
        let indicator = MacScreenShareIndicator()
        defer { indicator.setVisible(false) }

        var menuRequests = 0
        indicator.menuItem = { action in
            menuRequests += 1
            return NSMenuItem(title: action.rawValue, action: nil, keyEquivalent: "")
        }

        indicator.setVisible(true)
        #expect(indicator.menuRebuildCount == 1)

        // Updating with new title rebuilds the menu once.
        indicator.update(title: "Viewing on Studio", offersRevoke: true, offersTurnOff: false)
        #expect(indicator.menuRebuildCount == 2)
        let requestsAfterFirstUpdate = menuRequests

        // Repeat update with identical title and flags hits the menu cache.
        indicator.update(title: "Viewing on Studio", offersRevoke: true, offersTurnOff: false)
        #expect(indicator.menuRebuildCount == 2)
        #expect(menuRequests == requestsAfterFirstUpdate)

        // Changing offersRevoke invalidates the menu cache.
        indicator.update(title: "Viewing on Studio", offersRevoke: false, offersTurnOff: false)
        #expect(indicator.menuRebuildCount == 3)

        // Hiding and showing resets the cache and rebuilds for the fresh status item.
        indicator.setVisible(false)
        indicator.setVisible(true)
        #expect(indicator.menuRebuildCount == 4)
    }
}
