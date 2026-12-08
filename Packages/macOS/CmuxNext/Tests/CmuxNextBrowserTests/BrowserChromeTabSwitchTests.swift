import AppKit
@testable import CmuxNextBrowser
import CmuxNextTestSupport
import CmuxNextWakeupsTestSupport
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

        // A freshly created Chromium tab applies `.addressPending(pageURL)` before its native browser attaches, then
        // enters `.provisional` on `.started(id, url: pageURL)` (with `security == .none`) and may emit `about:blank`:
        // the hold must survive all three so neither the URL, security chip, nor trailing icons flicker before commit.
        waking.simulate(.addressPending(pageURL))
        for _ in 0..<4 { await Task.yield() }
        waking.simulate(.started(waking.makeNavigationID(), url: pageURL))
        for _ in 0..<4 { await Task.yield() }
        waking.simulate(.urlChanged(try #require(URL(string: "about:blank"))))
        for _ in 0..<4 { await Task.yield() }
        #expect(bar.displayedText == "example.com/app")
        #expect(!bar.egressButton.isHidden)
        #expect(!bar.annotateButton.isHidden)
        #expect(!bar.starButton.isHidden)

        // Once a real load commits a different URL, the hold ends and the live address takes over.
        waking.load(otherURL)
        for _ in 0..<4 { await Task.yield() }
        #expect(bar.displayedText == "other.example")
        #expect(!bar.annotateButton.isHidden)
    }

    @Test func wakingAddressPreservesNotSecureChipAcrossProvisionalLocalhostLoad() async throws {
        let engine = MockBrowserEngine(kind: .cef)
        let localhostURL = try #require(URL(string: "http://localhost:3000/"))
        let waking = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        let state = BrowserChromeTabState()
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
        chrome.holdAddress(whileWaking: BrowserTabState(url: localhostURL, title: "Directory listing", security: .insecure))

        #expect(chrome.addressBar.chip.indicator.label == .notSecure)
        let navID = waking.makeNavigationID()
        waking.simulate(.addressPending(localhostURL))
        for _ in 0..<4 { await Task.yield() }
        waking.simulate(.started(navID, url: localhostURL))
        for _ in 0..<4 { await Task.yield() }
        #expect(chrome.addressBar.chip.indicator.label == .notSecure, "provisional load must not drop Not secure before commit")
        waking.simulate(.committed(navID, url: localhostURL))
        for _ in 0..<4 { await Task.yield() }
        #expect(chrome.addressBar.chip.indicator.label == .notSecure)
    }

    @Test func pageSwapHoldKeepsPaintedPageAboveUnpaintedReplacementAndHandlesRapidDoubleSwap() throws {
        let engine = MockBrowserEngine(kind: .cef)
        let pageURL = try #require(URL(string: "http://localhost:3000/"))
        let pinned = CEFExtensionAction(id: "ext-1", name: "Pinned", title: "Pinned", isEnabled: true, isPinned: true)
        let favicon = NSImage(size: NSSize(width: 16, height: 16))

        let oldTab = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        oldTab.showsExtensionToolbar = true
        oldTab.extensionActions = [pinned]
        oldTab.favicon = favicon
        let oldEntry = BrowserEntry(tab: oldTab)
        oldEntry.state.bookmarkStar = .off
        oldEntry.state.egressSwitch = { _ in BrowserEgressSwitch(choice: .local, leavesFromCloud: false, machineName: "Cloud") }

        let chrome = BrowserChromeView(tab: oldTab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        chrome.frame = window.contentLayoutRect
        window.contentView = chrome
        chrome.bind(oldTab, state: oldEntry.state)
        chrome.layoutSubtreeIfNeeded()

        let replacement = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        replacement.showsExtensionToolbar = true
        replacement.awaitsSwapPaint = true
        BrowserChromeTabState.seedReroutePage(replacement, from: oldTab, sameHost: true)
        let replacementEntry = BrowserEntry(tab: replacement)
        replacementEntry.state.egressSwitch = oldEntry.state.egressSwitch
        replacementEntry.state.carryPresentation(from: oldEntry, targetURL: pageURL)
        replacementEntry.state.holdAddress(whileWaking: oldEntry.effectiveState)
        let firstHandoff = BrowserPageSwapHandoff(outgoing: oldEntry)
        replacementEntry.state.pendingPageSwap = firstHandoff

        chrome.bind(replacement, state: replacementEntry.state)
        firstHandoff.closeIfUnclaimed()
        chrome.layoutSubtreeIfNeeded()

        #expect(chrome.pageSwapHold.isActive)
        #expect(!oldTab.isClosed, "old painted page stays open until replacement paints")
        #expect(replacement.favicon === favicon)
        #expect(chrome.extensionToolbar.visibleIDs == ["ext-1"], "pinned extension stays mounted across reroute")
        #expect(chrome.addressBar.displayedText == "http://localhost:3000")
        #expect(chrome.addressBar.chip.indicator.label == .notSecure)
        #expect(!chrome.addressBar.egressButton.isHidden && !chrome.addressBar.annotateButton.isHidden && !chrome.addressBar.starButton.isHidden)
        let subviews = chrome.contentContainer.subviews
        let oldIndex = try #require(subviews.firstIndex { $0 === oldTab.contentView })
        let newIndex = try #require(subviews.firstIndex { $0 === replacement.contentView })
        #expect(newIndex < oldIndex, "unpainted replacement boots underneath the still-painted old page")
        #expect(!oldTab.contentView.isHidden && !replacement.contentView.isHidden)

        // Rapid second toggle while still held: close intermediate unpainted page immediately and keep original old page on top.
        let third = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        third.showsExtensionToolbar = true
        third.awaitsSwapPaint = true
        BrowserChromeTabState.seedReroutePage(third, from: replacement, sameHost: true)
        let thirdEntry = BrowserEntry(tab: third)
        thirdEntry.state.egressSwitch = { _ in BrowserEgressSwitch(choice: .cloud, leavesFromCloud: true, machineName: "Cloud") }
        thirdEntry.state.carryPresentation(from: replacementEntry, targetURL: pageURL)
        thirdEntry.state.holdAddress(whileWaking: replacementEntry.effectiveState)
        let secondHandoff = BrowserPageSwapHandoff(outgoing: replacementEntry)
        thirdEntry.state.pendingPageSwap = secondHandoff

        chrome.bind(third, state: thirdEntry.state)
        secondHandoff.closeIfUnclaimed()

        #expect(replacement.isClosed, "unpainted intermediate page retires immediately on rapid double-swap")
        #expect(!oldTab.isClosed, "original painted page remains on top while third page boots")
        #expect(chrome.contentContainer.subviews.contains { $0 === oldTab.contentView })
        #expect(chrome.contentContainer.subviews.contains { $0 === third.contentView })

        // First paint settles: old page removes and closes atomically.
        third.notifySwapSettled()
        #expect(!chrome.pageSwapHold.isActive)
        #expect(oldTab.isClosed)
        #expect(oldTab.contentView.superview == nil)
        #expect(third.contentView.superview === chrome.contentContainer)

        window.close()
        BrowserPageRetirement(tab: third, chrome: chrome).retire()
    }

    @Test func pageSwapHoldRevealsOnDeadlineAndCancelsOnTabSwitchOrUnclaimedHandoff() async throws {
        let engine = MockBrowserEngine(kind: .cef)
        let pageURL = try #require(URL(string: "http://localhost:3000/"))

        // Unclaimed handoff (e.g. background tab) closes immediately.
        let background = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        let unclaimed = BrowserPageSwapHandoff(outgoing: BrowserEntry(tab: background))
        unclaimed.closeIfUnclaimed()
        #expect(background.isClosed)

        // Deadline reveal using a manual clock.
        let clock = ManualClock()
        let oldA = engine.makeMockTab(BrowserTabConfiguration(initialURL: pageURL))
        let oldEntryA = BrowserEntry(tab: oldA)
        let chrome = BrowserChromeView(tab: oldA)
        chrome.pageSwapHold.clock = clock
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        chrome.frame = window.contentLayoutRect
        window.contentView = chrome
        chrome.bind(oldA, state: oldEntryA.state)

        let slow = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        slow.awaitsSwapPaint = true
        let slowEntry = BrowserEntry(tab: slow)
        let handoffA = BrowserPageSwapHandoff(outgoing: oldEntryA)
        slowEntry.state.pendingPageSwap = handoffA
        chrome.bind(slow, state: slowEntry.state)
        handoffA.closeIfUnclaimed()
        #expect(chrome.pageSwapHold.isActive && !oldA.isClosed)

        try await clock.waitForSleeper()
        clock.advance(by: BrowserPageSwapHold.defaultLimit)
        for _ in 0..<50 where chrome.pageSwapHold.isActive { await Task.yield() }
        #expect(!chrome.pageSwapHold.isActive && oldA.isClosed)

        // Switching to another tab cancels an active hold immediately.
        let slow2 = engine.makeMockTab(BrowserTabConfiguration(initialURL: nil))
        slow2.awaitsSwapPaint = true
        let slow2Entry = BrowserEntry(tab: slow2)
        let handoffB = BrowserPageSwapHandoff(outgoing: slowEntry)
        slow2Entry.state.pendingPageSwap = handoffB
        chrome.bind(slow2, state: slow2Entry.state)
        handoffB.closeIfUnclaimed()
        #expect(chrome.pageSwapHold.isActive && !slow.isClosed)

        let otherTab = engine.makeMockTab(BrowserTabConfiguration(initialURL: try #require(URL(string: "https://other.example/"))))
        let otherState = BrowserChromeTabState()
        chrome.bind(otherTab, state: otherState)
        #expect(!chrome.pageSwapHold.isActive && slow.isClosed)

        window.close()
        BrowserPageRetirement(tab: otherTab, chrome: chrome).retire()
        slow2.close()
    }
}
