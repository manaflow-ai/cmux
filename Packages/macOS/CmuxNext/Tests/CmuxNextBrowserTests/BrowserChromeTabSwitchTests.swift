import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import Foundation
import Testing

/// One chrome per pane (lead decision 2026-11-03, #32909 step B, Chrome's model): a pane's browser tabs
/// share one `BrowserChromeView`, and a tab switch rebinds it. Each tab's own toolbar state comes back
/// exactly when it shows again: the omnibar text left there, the find pill and its query, design mode,
/// the hidden omnibar row; and its page stays in the window, hidden, so the switch moves no window.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserChromeTabSwitchTests {
    struct Pane {
        let window: NSWindow
        let chrome: BrowserChromeView
        let a: MockBrowserTab, b: MockBrowserTab
        let stateA = BrowserChromeTabState(), stateB = BrowserChromeTabState()

        init() {
            a = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://a.example/")))
            b = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://b.example/")))
            a.load(URL(string: "https://a.example/")!)
            b.load(URL(string: "https://b.example/")!)
            chrome = BrowserChromeView(tab: a)
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            chrome.frame = window.contentLayoutRect
            window.contentView = chrome
            chrome.bind(a, state: stateA)
            chrome.layoutSubtreeIfNeeded()
        }

        func show(_ tab: MockBrowserTab) async {
            chrome.bind(tab, state: tab === a ? stateA : stateB)
            chrome.layoutSubtreeIfNeeded()
            for _ in 0..<8 { await Task.yield() }
        }

        func tearDown() {
            window.close()
            BrowserPageRetirement(tab: a, chrome: chrome).retire()
            b.close()
        }
    }

    @Test func theOmnibarTextLeftInATabComesBackWithIt() async {
        let pane = Pane()
        defer { pane.tearDown() }
        await pane.show(pane.a)
        let bar = pane.chrome.addressBar
        bar.controller.send(.focusGained(.keyboard))
        bar.controller.send(.fieldChanged(OmnibarInput.Field(text: "half typed", selection: NSRange(location: 10, length: 0)), .insert))
        await pane.show(pane.b)
        #expect(!bar.displayedText.contains("half typed"), "tab B shows its own address, not A's typing: \(bar.displayedText)")
        await pane.show(pane.a)
        #expect(bar.displayedText == "half typed", "tab A's typing came back: \(bar.displayedText)")
    }

    @Test func theFindPillAndItsQueryComeBackWithTheirTab() async {
        let pane = Pane()
        defer { pane.tearDown() }
        await pane.show(pane.a)
        pane.chrome.showFindBar()
        pane.chrome.findBar.pill.query = "needle"
        await pane.show(pane.b)
        #expect(pane.chrome.shownFindBar == nil, "tab B has no find pill")
        await pane.show(pane.a)
        #expect(pane.chrome.shownFindBar?.pill.query == "needle", "tab A's find pill and query came back")
    }

    @Test func designModeAndTheHiddenOmnibarArePerTab() async {
        let pane = Pane()
        defer { pane.tearDown() }
        await pane.show(pane.a)
        pane.chrome.toolbarButtons.modes.designMode = true
        pane.chrome.isOmnibarHidden = true
        await pane.show(pane.b)
        #expect(!pane.chrome.toolbarButtons.modes.designMode, "design mode is tab A's")
        #expect(!pane.chrome.isOmnibarHidden, "the hidden omnibar row is tab A's")
        await pane.show(pane.a)
        #expect(pane.chrome.toolbarButtons.modes.designMode)
        #expect(pane.chrome.isOmnibarHidden)
    }

    @Test func aSwitchKeepsTheOtherPageInTheWindowHidden() async {
        let pane = Pane()
        defer { pane.tearDown() }
        await pane.show(pane.b)
        #expect(pane.a.contentView.window === pane.window, "tab A's page stayed in the window: no child-window re-add on the way back")
        #expect(pane.a.contentView.isHidden)
        await pane.show(pane.a)
        #expect(!pane.a.contentView.isHidden && pane.b.contentView.isHidden)
        let pinned = pane.chrome.contentContainer.constraints.filter { $0.firstItem === pane.a.contentView || $0.secondItem === pane.a.contentView }
        #expect(pinned.count == 4, "the page is pinned to the page area once, not once per switch: \(pinned.count)")
    }

    @Test func switchingBetweenBlankAndWebPageUpdatesAnnotatePageImmediately() throws {
        let engine = MockBrowserEngine(kind: .cef)
        let webURL = try #require(URL(string: "https://example.com/"))
        let blank = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let web = engine.makeMockTab(BrowserTabConfiguration(initialURL: webURL))
        let recreated = engine.makeMockTab(BrowserTabConfiguration(initialURL: webURL))
        let stateBlank = BrowserChromeTabState(), stateWeb = BrowserChromeTabState(), stateRecreated = BrowserChromeTabState()
        let chrome = BrowserChromeView(tab: blank)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
            BrowserPageRetirement(tab: recreated, chrome: chrome).retire()
            blank.close()
            web.close()
        }
        chrome.frame = window.contentLayoutRect
        window.contentView = chrome
        chrome.bind(blank, state: stateBlank)
        #expect(chrome.addressBar.annotateButton.isHidden, "blank tab hides Annotate Page")

        // Switching from blank -> web must show Annotate Page right away (onFacts must not read the stale leaving tab).
        chrome.bind(web, state: stateWeb)
        #expect(!chrome.addressBar.annotateButton.isHidden, "web tab shows Annotate Page immediately after binding from blank")

        // Switching from web -> blank must hide Annotate Page right away (never leaking the leaving web tab's state).
        chrome.bind(blank, state: stateBlank)
        #expect(chrome.addressBar.annotateButton.isHidden, "blank tab hides Annotate Page immediately after leaving a web tab")

        // Retiring the bound web tab drops chrome to a blank DeferredBrowserTab; rebinding a replacement web tab must restore Annotate Page.
        chrome.bind(web, state: stateWeb)
        #expect(!chrome.addressBar.annotateButton.isHidden)
        BrowserTabRetirement(tab: web, state: stateWeb).retire()
        #expect(chrome.addressBar.annotateButton.isHidden)
        chrome.bind(recreated, state: stateRecreated)
        #expect(!chrome.addressBar.annotateButton.isHidden, "replacement web tab restores Annotate Page immediately after retirement")
    }

    /// The chrome follows its tab's state in the turn after a change (`ObservationLoop`: one render per turn), so each
    /// step lets that render run before the bar is read. Read in the step's own turn, the bar still shows what it
    /// showed before, whatever the hold does.
    @Test func wakingAddressPreservesTrailingOmnibarIconsAcrossPendingAndBlankStates() async throws {
        let engine = MockBrowserEngine(kind: .cef)
        let pageURL = try #require(URL(string: "https://example.com/app"))
        let otherURL = try #require(URL(string: "https://other.example/"))
        let waking = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let state = BrowserChromeTabState()
        state.bookmarkStar = .off
        state.egressSwitch = { _ in BrowserEgressSwitch(choice: .local, leavesFromCloud: false, machineName: "Cloud") }
        let chrome = BrowserChromeView(tab: waking)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            window.close()
            BrowserPageRetirement(tab: waking, chrome: chrome).retire()
        }
        chrome.frame = window.contentLayoutRect
        window.contentView = chrome
        chrome.bind(waking, state: state)
        chrome.holdAddress(whileWaking: BrowserTabState(url: pageURL, title: "Example", security: .secure))

        let bar = chrome.addressBar
        #expect(bar.displayedText == "example.com/app")
        #expect(!bar.egressButton.isHidden)
        #expect(!bar.annotateButton.isHidden)
        #expect(!bar.starButton.isHidden)

        // A freshly created Chromium tab applies `.addressPending(pageURL)` before its native browser attaches and may
        // then emit `about:blank` while starting: the hold must survive `.addressPending` and keep every trailing icon.
        waking.simulate(.addressPending(pageURL))
        waking.simulate(.urlChanged(try #require(URL(string: "about:blank"))))
        for _ in 0..<8 { await Task.yield() }
        #expect(bar.displayedText == "example.com/app")
        #expect(!bar.egressButton.isHidden)
        #expect(!bar.annotateButton.isHidden)
        #expect(!bar.starButton.isHidden)

        // Once a real load commits a different URL, the hold ends and the live address takes over.
        waking.load(otherURL)
        for _ in 0..<8 { await Task.yield() }
        #expect(bar.displayedText == "other.example")
        #expect(!bar.annotateButton.isHidden)
    }

    @Test func releasingAClosedTabWipesTypedOmnibarTextAndHiddenState() async {
        let pane = Pane()
        defer { pane.tearDown() }
        await pane.show(pane.a)
        let bar = pane.chrome.addressBar
        bar.controller.send(.focusGained(.keyboard))
        bar.controller.send(.fieldChanged(OmnibarInput.Field(text: "secret draft", selection: NSRange(location: 12, length: 0)), .insert))
        pane.chrome.isOmnibarHidden = true

        BrowserTabRetirement(tab: pane.a, state: pane.stateA).retire()
        #expect(bar.displayedText.isEmpty, "released chrome must not keep the closed tab's typed text: \(bar.displayedText)")
        #expect(!bar.isEditing, "released chrome must not remain editing")
        #expect(!pane.chrome.isOmnibarHidden, "released chrome must reset isOmnibarHidden")

        await pane.show(pane.b)
        #expect(bar.displayedText == "b.example")
        #expect(!pane.chrome.isOmnibarHidden)
    }

    @Test func awaitNewTabClearsLeavingTabChromeAndRestoresOnCancel() async throws {
        let pane = Pane()
        defer { pane.tearDown() }
        pane.stateA.bookmarkStar = .on
        pane.stateA.machineBadge = { _ in ("Remote", "Remote machine") }
        pane.stateA.egressSwitch = { _ in BrowserEgressSwitch(choice: .local, leavesFromCloud: false, machineName: "Cloud") }
        pane.stateA.showsFocusModeIndicator = true
        await pane.show(pane.a)
        pane.chrome.isOmnibarHidden = true

        pane.chrome.awaitNewTab()
        let bar = pane.chrome.addressBar
        #expect(bar.displayedText.isEmpty)
        #expect(!pane.chrome.isOmnibarHidden, "awaiting new tab must not inherit the leaving tab's hidden omnibar")
        #expect(bar.bookmarkStarState == .hidden)
        #expect(bar.egressSwitch == nil)
        #expect(!bar.showsFocusModeBadge)

        // Cancelling the awaited tab rebinds tab A and brings back all of tab A's chrome state.
        await pane.show(pane.a)
        #expect(bar.displayedText == "a.example")
        #expect(pane.chrome.isOmnibarHidden)
        #expect(bar.bookmarkStarState == .on)
        #expect(bar.egressSwitch != nil)
        #expect(bar.showsFocusModeBadge)
    }

    @Test func firstTimeBrowserTabSwitchAvoidsDuplicateChromeUpdates() async {
        let pane = Pane()
        defer { pane.tearDown() }
        await pane.show(pane.a)
        var chromeUpdates = 0
        pane.chrome.addressBar.benchProbe = { mark in
            if mark == "chrome.update" { chromeUpdates += 1 }
        }
        await pane.show(pane.b)
        #expect(chromeUpdates <= 1, "first-time browser tab switch should run updateChrome() at most once, got \(chromeUpdates)")
    }

    @Test func reentrantTabSwitchDuringOpenNeverLeaksTargetURLIntoLeavingTab() async throws {
        let pane = Pane()
        defer { pane.tearDown() }
        pane.stateA.onOpenURL = { _, _ in
            // Simulates Cmd-Return opening/focusing tab B synchronously inside OmnibarController.step.
            pane.chrome.bind(pane.b, state: pane.stateB)
        }
        await pane.show(pane.a)
        let bar = pane.chrome.addressBar
        bar.controller.send(.focusGained(.keyboard))
        bar.controller.send(.fieldChanged(OmnibarInput.Field(text: "https://target.example/", selection: NSRange(location: 23, length: 0)), .insert))
        bar.controller.send(.key(.enter(.newForegroundTab)))
        #expect(pane.chrome.shows(pane.stateB))
        #expect(bar.displayedText == "b.example", "tab B must show its own URL, not the committed target: \(bar.displayedText)")

        await pane.show(pane.a)
        #expect(bar.displayedText == "a.example", "returning to tab A must show tab A's URL, never a stale committing URL: \(bar.displayedText)")
    }

    @Test func restorePreservesShowsFullURLsAndClearsPendingSearch() async {
        let pane = Pane()
        defer { pane.tearDown() }
        await pane.show(pane.a)
        let bar = pane.chrome.addressBar
        bar.suggestionEngine.display.showsFullURLs = true
        bar.controller.send(.showFullURLsChanged(true))
        bar.beginSearch() // queues pendingSearch while unfocused on tab A

        await pane.show(pane.b)
        #expect(bar.controller.state.showsFullURLs, "restoring a fresh tab must keep showsFullURLs")
        #expect(bar.displayedText == "https://b.example/", "fresh tab must honor showsFullURLs: \(bar.displayedText)")
        bar.controller.send(.focusGained(.keyboard))
        #expect(bar.controller.state.keyword == nil, "tab A's pendingSearch must not leak into tab B")
    }

    @Test func newTabOmnibarRowResetWipesTypedTextAndHiddenState() {
        let actions = NewTabOmnibarRow.Actions(open: { _, _ in }, focusPage: {}, press: { _, _ in }, extensions: { nil })
        let row = NewTabOmnibarRow(key: "nt-1", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, actions: actions)
        let bar = row.chrome.addressBar
        bar.controller.send(.focusGained(.keyboard))
        bar.controller.send(.fieldChanged(OmnibarInput.Field(text: "typed on tab 1", selection: NSRange(location: 14, length: 0)), .insert))
        row.chrome.isOmnibarHidden = true

        row.resetOmnibarState()
        #expect(bar.displayedText.isEmpty)
        #expect(!bar.isEditing)
        #expect(!row.chrome.isOmnibarHidden)
    }
}
