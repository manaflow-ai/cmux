import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
import CmuxNextTestSupport
import Foundation
import Testing

/// Leo, 2026-11-28, on the relaunch after Restart to Update: "first frame is good, second frame ruins it, then the
/// settled frame is the same as the first frame so you shouldnt have torn down during second frame". A restored
/// Chromium tab shows its stand-in (`DeferredBrowserTab(restoresPage: true)`) in the relaunch's first frame; the
/// relaunch bench saw the browser toolbar lay itself out again 60-180 ms later, when the page took over: the
/// Extensions (puzzle) button and the site's zoom button appeared, and the address bar narrowed 406 -> 343 pt.
/// The stand-in now shows the puzzle and follows the site's zoom, so the page that takes over changes nothing.
@MainActor @Suite(.serialized, .closesItsWindows) struct RestoredTabToolbarFirstFrameTests {
    static let url = URL(string: "https://example.com")!

    struct Look: Equatable {
        var address: NSRect
        var buttons: NSRect
        var extensions: NSRect
        var puzzle: Bool
        var zoom: Double
    }

    static func look(_ chrome: BrowserChromeView) -> Look {
        chrome.layoutSubtreeIfNeeded()
        return Look(address: chrome.addressBar.frame, buttons: chrome.toolbarButtons.frame, extensions: chrome.extensionSlot.frame,
                    puzzle: chrome.extensionToolbar.isShowingExtensions, zoom: chrome.tab.state.zoom)
    }

    @Test(arguments: [1.0, 1.25])
    func thePageThatTakesOverMovesNothingInTheToolbar(siteZoom: Double) async throws {
        let levels = SiteZoomLevels(directory: nil, offTheRecord: OffTheRecordProfiles())
        if siteZoom != 1 { levels.set(siteZoom, host: "example.com", profile: .default) }
        let standIn = DeferredBrowserTab(id: .random(), engine: .cef, url: Self.url, title: "Page", restoresPage: true, siteZoom: levels)
        let chrome = BrowserChromeView(tab: standIn)
        let window = ToolbarButtonsStateTests.window(chrome)
        defer { window.close() }
        defer { chrome.closePopupPanels() }
        await ToolbarButtonsStateTests.settle()
        let first = Self.look(chrome)
        #expect(first.puzzle, "the stand-in of a Chromium tab shows the Extensions button its page will")
        #expect(abs(first.zoom - siteZoom) < 0.001, "the stand-in takes the site's zoom in the first frame")

        // The page that takes over, on the same site (example.com).
        let page = ToolbarButtonsStateTests.chromiumTab([])
        chrome.tab = page
        await ToolbarButtonsStateTests.settle()
        let settled = Self.look(chrome)
        #expect(settled == first, "the toolbar laid itself out again when the page took over: \(first) -> \(settled)")
    }

    /// A WebKit stand-in, or one that is not a restored page, keeps its old look: no puzzle.
    @Test func aStandInThatIsNotARestoredChromiumPageShowsNoPuzzle() async {
        for standIn in [DeferredBrowserTab(id: .random(), engine: .webkit, url: Self.url, title: nil, restoresPage: true),
                        DeferredBrowserTab(id: .random(), engine: .cef, url: Self.url, title: nil)] {
            let chrome = BrowserChromeView(tab: standIn)
            let window = ToolbarButtonsStateTests.window(chrome)
            await ToolbarButtonsStateTests.settle()
            #expect(!chrome.extensionToolbar.isShowingExtensions)
            chrome.closePopupPanels()
            window.close()
        }
    }
}
