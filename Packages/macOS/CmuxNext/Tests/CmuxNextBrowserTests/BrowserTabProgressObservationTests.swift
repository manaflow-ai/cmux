import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import Foundation
import Testing

@MainActor @Suite(.serialized) struct BrowserTabProgressObservationTests {
    /// High-frequency `.progress` ticks must update `state.progress` and `loadProgress`
    /// without waking `tab.state` observers, `BrowserChromeView.render()`, or `BrowserToolbarButtonsView.render()`.
    @Test func progressTicksDoNotWakeStateObserversOrReRenderChrome() async throws {
        let engine = MockBrowserEngine(kind: .cef, completesNavigationsImmediately: false)
        let url = try #require(URL(string: "https://example.com/article"))
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        let design = DesignSettings()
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

        let baselineWakes = stateWakes
        let baselineToolbarRenders = chrome.toolbarButtons.renders
        let baselineReads = tab.stateReads

        // Simulate 50 Chromium OnLoadingProgressChange ticks (0.12 ... 0.99).
        for step in 1...50 {
            let value = 0.1 + (0.89 * Double(step) / 50.0)
            tab.simulate(.progress(value))
        }
        await NewTabQuietLoadTests.rendered()

        #expect(stateWakes == baselineWakes, "progress ticks must not wake tab.state observers")
        #expect(chrome.toolbarButtons.renders == baselineToolbarRenders, "progress ticks must not re-render toolbar buttons")
        #expect(tab.stateReads == baselineReads, "progress ticks must not re-read tab.state in chrome/toolbar observers")
        #expect(tab.state.progress > 0.98, "live progress remains readable on tab.state.progress")
        #expect(tab.loadProgress == tab.state.progress, "loadProgress matches state.progress")
    }

    /// Even with `browser.showLoadingBar` turned on, progress ticks update the progress line
    /// via `loadProgress` without waking `BrowserChromeView.render()` or `tab.state` observers.
    @Test func loadingBarEnabledUpdatesProgressWithoutFullChromeRender() async throws {
        let engine = MockBrowserEngine(kind: .cef, completesNavigationsImmediately: false)
        let url = try #require(URL(string: "https://example.com/"))
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        let design = DesignSettings()
        design.browserShowsLoadingBar = true
        let chrome = BrowserChromeView(tab: tab, design: design)
        chrome.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        chrome.layoutSubtreeIfNeeded()
        await NewTabQuietLoadTests.rendered()

        var stateWakes = 0
        var progressWakes = 0
        let stateLoop = ObservationLoop {
            _ = tab.state
            stateWakes += 1
        }
        let progressLoop = ObservationLoop {
            _ = tab.loadProgress
            progressWakes += 1
        }
        defer {
            stateLoop.cancel()
            progressLoop.cancel()
        }

        let baselineStateWakes = stateWakes
        let baselineToolbarRenders = chrome.toolbarButtons.renders
        let baselineProgressWakes = progressWakes

        for step in 1...20 {
            tab.simulate(.progress(0.1 + 0.04 * Double(step)))
        }
        await NewTabQuietLoadTests.rendered()

        #expect(progressWakes > baselineProgressWakes, "loadProgress observer wakes when progress advances")
        #expect(stateWakes == baselineStateWakes, "progress ticks must not wake tab.state observers")
        #expect(chrome.toolbarButtons.renders == baselineToolbarRenders, "toolbar buttons stay quiet during progress ticks")
        #expect(NewTabQuietLoadTests.progressBarOpacity(in: chrome) == 1)
    }

    /// A progress tick while the chrome waits for a new tab (Cmd-T) wakes the progress line's loop; it must stay
    /// armed, so when the same tab comes back (the new tab went before its page came) later progress and the end of
    /// the load still reach the line. On 757838153cc the loop read nothing tracked while awaiting and never ran
    /// again: the line stayed visible after the load ended.
    @Test func progressLineFollowsTheTabAfterAWaitForANewTab() async throws {
        let engine = MockBrowserEngine(kind: .cef, completesNavigationsImmediately: false)
        let url = try #require(URL(string: "https://example.com/"))
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        let design = DesignSettings()
        design.browserShowsLoadingBar = true
        let state = BrowserChromeTabState()
        let chrome = BrowserChromeView(tab: tab, design: design)
        chrome.bind(tab, state: state)
        chrome.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        chrome.layoutSubtreeIfNeeded()
        await NewTabQuietLoadTests.rendered()

        tab.simulate(.progress(0.3))
        await NewTabQuietLoadTests.rendered()
        #expect(NewTabQuietLoadTests.progressBarOpacity(in: chrome) == 1, "the loading bar shows while the page loads")

        chrome.awaitNewTab()
        tab.simulate(.progress(0.5))  // wakes the progress line's loop while it waits
        await NewTabQuietLoadTests.rendered()
        chrome.bind(tab, state: state)  // the same tab again
        await NewTabQuietLoadTests.rendered()

        tab.simulate(.progress(0.8))
        await NewTabQuietLoadTests.rendered()
        let width = try #require(Self.progressBarWidth(in: chrome))
        #expect(abs(width - 0.8 * Self.progressLineWidth(in: chrome)) < 0.5, "later progress reaches the line: \(width)")

        tab.simulate(.stopped)
        await NewTabQuietLoadTests.rendered()
        #expect(!tab.state.showsLoad)
        #expect(NewTabQuietLoadTests.progressBarOpacity(in: chrome) == 0, "the line hides when the load ends")
    }

    /// The load ends while the chrome waits for a new tab, and nothing changes after the same tab comes back: the line
    /// shows the tab as it is (hidden), not what it showed before the wait.
    @Test func progressLineHidesForALoadThatEndedDuringAWaitForANewTab() async throws {
        let engine = MockBrowserEngine(kind: .cef, completesNavigationsImmediately: false)
        let url = try #require(URL(string: "https://example.com/"))
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: url))
        let design = DesignSettings()
        design.browserShowsLoadingBar = true
        let state = BrowserChromeTabState()
        let chrome = BrowserChromeView(tab: tab, design: design)
        chrome.bind(tab, state: state)
        chrome.frame = NSRect(x: 0, y: 0, width: 900, height: 600)
        chrome.layoutSubtreeIfNeeded()
        await NewTabQuietLoadTests.rendered()

        tab.simulate(.progress(0.3))
        await NewTabQuietLoadTests.rendered()
        #expect(NewTabQuietLoadTests.progressBarOpacity(in: chrome) == 1, "the loading bar shows while the page loads")

        chrome.awaitNewTab()
        tab.simulate(.stopped)
        await NewTabQuietLoadTests.rendered()
        chrome.bind(tab, state: state)  // the same tab again
        await NewTabQuietLoadTests.rendered()
        #expect(NewTabQuietLoadTests.progressBarOpacity(in: chrome) == 0, "the load ended during the wait: the line hides")
    }

    private static func progressLine(in view: NSView) -> ProgressLineView? {
        if let line = view as? ProgressLineView { return line }
        return view.subviews.lazy.compactMap(progressLine(in:)).first
    }

    private static func progressBarWidth(in view: NSView) -> CGFloat? {
        progressLine(in: view)?.layer?.sublayers?.first?.frame.width
    }

    private static func progressLineWidth(in view: NSView) -> CGFloat {
        progressLine(in: view)?.bounds.width ?? 0
    }

    /// No-op state machine events (unchanged URL, title, history, regressed progress)
    /// must not trigger any Observation wake on `state` or `loadProgress`.
    @Test func noOpEventsSuppressObservationWakes() async throws {
        let observed = ObservableBrowserTabState()
        let nav = BrowserNavigationID(rawValue: 1)
        let url = try #require(URL(string: "https://example.com/"))
        observed.apply(.started(nav, url: url))
        observed.apply(.committed(nav, url: url))
        observed.apply(.titleChanged("Example"))
        observed.apply(.progress(0.6))

        var stateWakes = 0
        var progressWakes = 0
        let stateLoop = ObservationLoop {
            _ = observed.state
            stateWakes += 1
        }
        let progressLoop = ObservationLoop {
            _ = observed.loadProgress
            progressWakes += 1
        }
        defer {
            stateLoop.cancel()
            progressLoop.cancel()
        }

        let initialStateWakes = stateWakes
        let initialProgressWakes = progressWakes

        #expect(!observed.apply(.progress(0.5)))
        #expect(!observed.apply(.progress(0.6)))
        #expect(!observed.apply(.titleChanged("Example")))
        #expect(!observed.apply(.urlChanged(url)))
        #expect(!observed.apply(.historyChanged(canGoBack: false, canGoForward: false)))
        await NewTabQuietLoadTests.rendered()

        #expect(stateWakes == initialStateWakes, "no-op events must not wake state observers")
        #expect(progressWakes == initialProgressWakes, "regressed/duplicate progress must not wake progress observers")
    }
}
