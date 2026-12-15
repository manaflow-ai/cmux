import AppKit
@testable import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDesign
import Foundation
import Testing

/// Measurement (review of #84121): wakes of `tab.state` observers and of every chrome observation loop over one page
/// load (start, commit, 100 progress ticks, title, finish), each engine callback in its own main-actor turn as CEF
/// delivers them. Compiles at the base too (uses no API the PR adds).
@MainActor @Suite(.serialized) struct BrowserTabStateWakesPerLoadTests {
    @Test(arguments: [false, true]) func wakesPerPageLoad(loadingBar: Bool) async throws {
        let engine = MockBrowserEngine(kind: .cef, completesNavigationsImmediately: false)
        let url = try #require(URL(string: "https://example.com/"))
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        let design = DesignSettings()
        design.browserShowsLoadingBar = loadingBar
        let chrome = BrowserChromeView(tab: tab, design: design)
        chrome.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        chrome.layoutSubtreeIfNeeded()
        await NewTabQuietLoadTests.rendered()

        var stateWakes = 0
        let stateLoop = ObservationLoop {
            _ = tab.state
            stateWakes += 1
        }
        defer { stateLoop.cancel() }
        let baseStateWakes = stateWakes
        let baseToolbarRenders = chrome.toolbarButtons.renders
        let baseReads = tab.stateReads

        let target = try #require(URL(string: "https://example.com/next"))
        let nav = tab.makeNavigationID()
        let ticks = 100
        let wakes = ObservationWakes()
        let clock = ContinuousClock()
        let start = clock.now
        await ObservationWakes.$current.withValue(wakes) {
            tab.simulate(.started(nav, url: target)); await NewTabQuietLoadTests.rendered()
            tab.simulate(.committed(nav, url: target)); await NewTabQuietLoadTests.rendered()
            for step in 1...ticks {
                tab.simulate(.progress(0.1 + 0.89 * Double(step) / Double(ticks)))
                await NewTabQuietLoadTests.rendered()
            }
            tab.simulate(.titleChanged("Next")); await NewTabQuietLoadTests.rendered()
            tab.simulate(.finished(nav)); await NewTabQuietLoadTests.rendered()
        }
        let elapsed = clock.now - start

        let sites = wakes.bySite.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
        print("WAKES-PER-LOAD loadingBar=\(loadingBar) ticks=\(ticks) stateObserverWakes=\(stateWakes - baseStateWakes) "
            + "allLoopWakes=\(wakes.count) toolbarRenders=\(chrome.toolbarButtons.renders - baseToolbarRenders) "
            + "stateReads=\(tab.stateReads - baseReads) elapsed=\(elapsed) sites=[\(sites)]")
        #expect(!tab.state.isLoading)
    }
}
