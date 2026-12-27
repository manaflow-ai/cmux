import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Testing

/// ``ProfileBadgeView`` caches resolved SF Symbol and incognito images on the view instance so
/// repeated toolbar refreshes and tab switches avoid redundant CoreUI catalog lookups.
@MainActor @Suite struct ProfileBadgeSymbolCacheTests {
    @Test func cachesSymbolLookupsAcrossRepeatShowsAndProfileSwitches() {
        let view = ProfileBadgeView(side: 20)
        var symbolLookups: [String] = []
        let star = NSImage(size: NSSize(width: 12, height: 12))
        let bolt = NSImage(size: NSSize(width: 12, height: 12))
        view.resolveSymbol = { name in
            symbolLookups.append(name)
            return name == "star.fill" ? star : bolt
        }

        let work = BrowserProfileBadge(monogram: "star.fill", color: .blue, name: "Work")
        let personal = BrowserProfileBadge(monogram: "bolt.fill", color: .green, name: "Personal")

        view.show(work)
        view.show(work)
        view.show(personal)
        view.show(work)
        view.show(personal)

        #expect(symbolLookups == ["star.fill", "bolt.fill"])
        #expect(view.shownSymbol == "bolt.fill")
        #expect(view.shownText.isEmpty)
    }

    @Test func cachesIncognitoImageAndSkipsSymbolLookupForTextMonograms() {
        let view = ProfileBadgeView(side: 20)
        var symbolLookups = 0
        var incognitoLookups = 0
        let incognitoIcon = NSImage(size: NSSize(width: 12, height: 12))
        view.resolveSymbol = { _ in
            symbolLookups += 1
            return nil
        }
        view.resolveIncognito = { _ in
            incognitoLookups += 1
            return incognitoIcon
        }

        let letter = BrowserProfileBadge(monogram: "W", color: nil, name: "Work")
        let emoji = BrowserProfileBadge(monogram: "🚀", color: nil, name: "Launch")
        let incognito = BrowserProfileBadge.incognito(name: "Incognito")

        view.show(letter)
        view.show(emoji)
        view.show(incognito)
        view.show(letter)
        view.show(incognito)

        #expect(symbolLookups == 0)
        #expect(incognitoLookups == 1)
        #expect(view.shownSymbol == "browser.incognito")
    }

    @Test func doesNotPermanentlyCacheMissingSymbols() {
        let view = ProfileBadgeView(side: 20)
        var available = false
        var lookups = 0
        let resolved = NSImage(size: NSSize(width: 12, height: 12))
        view.resolveSymbol = { _ in
            lookups += 1
            return available ? resolved : nil
        }

        let badge = BrowserProfileBadge(monogram: "custom.symbol", color: nil, name: "Custom")
        view.show(badge)
        #expect(view.shownSymbol == nil)
        #expect(view.shownText == "custom.symbol")

        available = true
        view.show(badge)
        #expect(view.shownSymbol == "custom.symbol")
        #expect(lookups == 2)

        view.show(badge)
        #expect(lookups == 2)
    }
}
