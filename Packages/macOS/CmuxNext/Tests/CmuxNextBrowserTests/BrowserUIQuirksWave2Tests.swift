import AppKit
@testable import CmuxNextBrowser
import CmuxNextBrowserCore
@testable import CmuxNextDesign
import CmuxNextTestSupport
import Testing

@MainActor @Suite(.closesItsWindows)
struct BrowserUIQuirksWave2Tests {
    private static func drainMainRunLoop() {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {}
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
    }

    private final class FocusableView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    /// Minimal BrowserTab recording `find(..., findNext:)` and `clearFind()` calls.
    @MainActor
    private final class FindSpyTab: BrowserTab {
        struct FindCall: Equatable {
            let text: String
            let direction: BrowserFindDirection
            let caseSensitive: Bool
            let findNext: Bool
        }

        let id = BrowserTabID.random()
        let engineKind: BrowserEngineKind = .cef
        let profileID: BrowserProfileID = .default
        var presentation: BrowserPresentation = .inView
        let contentView: NSView = FocusableView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        var state = BrowserTabState()
        var favicon: NSImage?
        var pendingPrompts: [BrowserPrompt] = []
        var linkStatus: String?
        weak var delegate: (any BrowserTabDelegate)?
        weak var keyRouter: (any BrowserKeyRouting)?
        var onFindResult: ((BrowserFindResult) -> Void)?

        var findCalls: [FindCall] = []
        var clearFindCount = 0
        var nextFindResult = BrowserFindResult(matchFound: true, matchCount: 3, currentIndex: 1)
        var onBeforeReturnFindResult: ((FindSpyTab) -> Void)?

        func load(_ url: URL) {}
        func goBack() {}
        func goForward() {}
        func reload() {}
        func stop() {}
        func setFocused(_ focused: Bool) {}
        func setContentVisible(_ visible: Bool) {}
        func snapshot() async throws -> CGImage { throw BrowserTabError.snapshotUnavailable }
        func setZoom(_ zoom: Double) {}
        func exitContentFullscreen() {}
        func showDevTools() {}
        func evaluate(_ script: String, world: BrowserScriptWorld, gesture: BrowserScriptGesture) async throws -> BrowserJSValue { .null }
        func close() {}

        func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool) async -> BrowserFindResult {
            await find(text, direction: direction, caseSensitive: caseSensitive, findNext: true)
        }

        func find(_ text: String, direction: BrowserFindDirection, caseSensitive: Bool, findNext: Bool) async -> BrowserFindResult {
            findCalls.append(FindCall(text: text, direction: direction, caseSensitive: caseSensitive, findNext: findNext))
            if text.isEmpty {
                clearFind()
                return .none
            }
            let result = nextFindResult
            onBeforeReturnFindResult?(self)
            return result
        }

        func clearFind() {
            clearFindCount += 1
        }
    }

    // MARK: - Fix 2A: Browser toolbar GlassMenu focus restoration

    @Test(.enabled(if: !NSScreen.screens.isEmpty)) func toolbarGlassMenuDoesNotStealFocusOnOutsideClickOrLostKeysButRestoresOnEscapeAndToggle() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 420), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }
        let toolbar = BrowserToolbarButtonsView()
        let pageView = FocusableView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        let omnibarView = FocusableView(frame: NSRect(x: 200, y: 0, width: 200, height: 32))
        toolbar.frame = NSRect(x: 420, y: 0, width: 120, height: 32)
        window.contentView?.addSubview(pageView)
        window.contentView?.addSubview(omnibarView)
        window.contentView?.addSubview(toolbar)
        toolbar.refresh()

        // Outside click / lostKeys / window dismiss must NOT steal focus back from omnibarView.
        for dismissReason: NativePopupDismissReason in [.outsideClick, .lostKeys, .window] {
            window.makeFirstResponder(pageView)
            let menu = NSMenu()
            menu.addItem(withTitle: "Item", action: nil, keyEquivalent: "")
            toolbar.openGlass(menu, from: .overflow)
            let shown = toolbar.shownGlassMenu
            #expect(shown != nil)
            // Simulate user clicking or shortcutting into the omnibar.
            window.makeFirstResponder(omnibarView)
            shown?.host.dismiss(dismissReason)
            Self.drainMainRunLoop()
            #expect(window.firstResponder === omnibarView, "Dismissal via \(dismissReason) must not steal focus back to pageView")
        }

        // Escape DOES restore focus to pageView.
        window.makeFirstResponder(pageView)
        let escapeMenu = NSMenu()
        escapeMenu.addItem(withTitle: "Item", action: nil, keyEquivalent: "")
        toolbar.openGlass(escapeMenu, from: .overflow)
        let shownForEscape = toolbar.shownGlassMenu
        #expect(shownForEscape != nil)
        window.makeFirstResponder(nil)
        shownForEscape?.host.dismiss(.escape)
        Self.drainMainRunLoop()
        #expect(window.firstResponder === pageView, "Escape dismissal must restore focus to pageView")

        // Anchor toggle (programmatic close) DOES restore focus to pageView.
        window.makeFirstResponder(pageView)
        let toggleMenu = NSMenu()
        toggleMenu.addItem(withTitle: "Item", action: nil, keyEquivalent: "")
        toolbar.openGlass(toggleMenu, from: .overflow)
        #expect(toolbar.shownGlassMenu != nil)
        window.makeFirstResponder(nil)
        toolbar.openGlass(toggleMenu, from: .overflow)
        Self.drainMainRunLoop()
        #expect(window.firstResponder === pageView, "Toggling the toolbar menu closed must restore focus to pageView")
    }

    // MARK: - Fix 2B: PageInfoController focus restoration

    @Test(.enabled(if: !NSScreen.screens.isEmpty)) func pageInfoBubbleOnlyRestoresFocusOnEscapeToggleCloseOrReloadNeverOnOutsideClickLostKeysOrTabSwitch() {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 420), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }
        let tab = FindSpyTab()
        tab.state.url = URL(string: "https://example.com")
        let anchor = NSView(frame: NSRect(x: 20, y: 360, width: 28, height: 28))
        window.contentView?.addSubview(tab.contentView)
        window.contentView?.addSubview(anchor)

        var returnedCount = 0
        let controller = PageInfoController(tab: { tab }, anchor: { anchor })
        controller.onReturnFocus = { returnedCount += 1 }
        defer { controller.closePanel() }

        func openWithPageFocused() {
            window.makeFirstResponder(tab.contentView)
            controller.perform(.show(.main))
            #expect(controller.isShown)
        }

        // Outside click, lostKeys, window deactivation, and tabDidChange must NOT restore focus.
        for reason: NativePopupDismissReason in [.outsideClick, .lostKeys, .window] {
            openWithPageFocused()
            controller.popup.dismiss(reason)
            #expect(returnedCount == 0, "PageInfo dismiss(\(reason)) must not steal focus back")
        }

        openWithPageFocused()
        controller.tabDidChange()
        #expect(returnedCount == 0, "PageInfo tabDidChange() must not steal focus back")

        // Escape, toggle, and .reload DO restore focus (each once).
        openWithPageFocused()
        controller.popup.dismiss(.escape)
        #expect(returnedCount == 1)

        openWithPageFocused()
        controller.toggle()
        #expect(returnedCount == 2)

        openWithPageFocused()
        controller.perform(.reload)
        #expect(returnedCount == 3)
    }

    // MARK: - Fix 3: CEF Find-in-Page & FindBarView

    @Test func cefFindRequestsDiscardsStaleSupersededIdentifiersAndDeliversFresherUpdates() async {
        var requests = CEFFindRequests()
        var lateUpdates: [BrowserFindResult] = []
        requests.onResult = { lateUpdates.append($0) }

        // Case 1: R1 emits intermediate event id=1, then R2 supersedes R1 -> R1 final (id=1) is discarded, R2 final (id=2) resolves.
        let r2Result: BrowserFindResult = await withCheckedContinuation { c2 in
            Task { @MainActor in
                let r1Cancelled: BrowserFindResult = await withCheckedContinuation { c1 in
                    _ = requests.begin(c1)
                    requests.result(identifier: 1, count: 40, active: 1, isFinal: false)
                    _ = requests.begin(c2)
                }
                #expect(r1Cancelled == .none)
                requests.result(identifier: 1, count: 40, active: 1, isFinal: true) // stale R1: must be dropped
                requests.result(identifier: 2, count: 3, active: 1, isFinal: true)  // fresh R2: must resolve c2
            }
        }
        #expect(r2Result == BrowserFindResult(matchFound: true, matchCount: 3, currentIndex: 1))
        #expect(lateUpdates.isEmpty)

        // Case 2: R3 emits nothing before R4 starts; R3's final (id=3) races ahead, then R4's final (id=4) arrives via onResult.
        let racedResult: BrowserFindResult = await withCheckedContinuation { c4 in
            Task { @MainActor in
                let r3Cancelled: BrowserFindResult = await withCheckedContinuation { c3 in
                    _ = requests.begin(c3)
                    _ = requests.begin(c4)
                }
                #expect(r3Cancelled == .none)
                requests.result(identifier: 3, count: 12, active: 1, isFinal: true)
            }
        }
        #expect(racedResult.matchCount == 12)
        requests.result(identifier: 4, count: 2, active: 1, isFinal: true)
        #expect(lateUpdates == [BrowserFindResult(matchFound: true, matchCount: 2, currentIndex: 1)])

        // Case 3: cancel() drops all late results even with higher identifiers.
        requests.cancel()
        requests.result(identifier: 5, count: 9, active: 1, isFinal: true)
        #expect(lateUpdates.count == 1)
    }

    @Test func findBarUsesFindNextFalseForTypingFocusAndMatchCaseAndClearsOnEmptyOrHide() async {
        let tab = FindSpyTab()
        let bar = FindBarView(frame: NSRect(x: 0, y: 0, width: 260, height: 32))
        bar.tab = tab

        // Typing uses findNext: false.
        bar.pill.simulateTyping("foo")
        await Task.yield()
        #expect(tab.findCalls.last == FindSpyTab.FindCall(text: "foo", direction: .forward, caseSensitive: false, findNext: false))

        // Focus (Cmd-F) with existing query uses findNext: false (no match jump).
        bar.focus()
        await Task.yield()
        #expect(tab.findCalls.last == FindSpyTab.FindCall(text: "foo", direction: .forward, caseSensitive: false, findNext: false))

        // Toggling match case (Aa) uses findNext: false.
        bar.pill.onMatchCaseChange?(true)
        await Task.yield()
        #expect(tab.findCalls.last?.findNext == false)

        // Stepping next / previous uses findNext: true.
        bar.findNext()
        await Task.yield()
        #expect(tab.findCalls.last == FindSpyTab.FindCall(text: "foo", direction: .forward, caseSensitive: false, findNext: true))

        bar.findPrevious()
        await Task.yield()
        #expect(tab.findCalls.last == FindSpyTab.FindCall(text: "foo", direction: .backward, caseSensitive: false, findNext: true))

        // Late fresher result updates pill count while active.
        tab.onFindResult?(BrowserFindResult(matchFound: true, matchCount: 7, currentIndex: 2))
        #expect(bar.pill.countText.contains("2") && bar.pill.countText.contains("7"))

        // Clearing query calls clearFind() immediately and clears count.
        let clearsBefore = tab.clearFindCount
        bar.pill.simulateTyping("")
        #expect(tab.clearFindCount == clearsBefore + 1)
        #expect(bar.pill.countText.isEmpty)

        // Late result after clearing is ignored.
        tab.onFindResult?(BrowserFindResult(matchFound: true, matchCount: 7, currentIndex: 2))
        #expect(bar.pill.countText.isEmpty)
    }

    @Test func findBarDoesNotOverwriteNewerLiveResultWithOlderResumedTaskResult() async {
        let tab = FindSpyTab()
        let bar = FindBarView(frame: NSRect(x: 0, y: 0, width: 260, height: 32))
        bar.tab = tab
        tab.nextFindResult = BrowserFindResult(matchFound: true, matchCount: 42, currentIndex: 1)
        // Simulate Chromium delivering a fresher final via onFindResult BEFORE the awaited task resumes with the older count.
        tab.onBeforeReturnFindResult = { spy in
            spy.onFindResult?(BrowserFindResult(matchFound: true, matchCount: 2, currentIndex: 1))
        }

        bar.pill.simulateTyping("ab")
        await Task.yield()
        await Task.yield()
        #expect(bar.pill.countText.contains("2") && !bar.pill.countText.contains("42"),
                "Older resumed find task must not overwrite a newer count already delivered via onFindResult")
    }

    @Test func clearingOrStoppingBeforeQueuedFindTaskStartsNeverCallsEngineFind() async {
        let tab = FindSpyTab()
        let bar = FindBarView(frame: NSRect(x: 0, y: 0, width: 260, height: 32))
        bar.tab = tab

        // Type and immediately clear before the queued Task runs.
        bar.pill.simulateTyping("abc")
        bar.pill.simulateTyping("")
        await Task.yield()
        await Task.yield()
        #expect(tab.findCalls.isEmpty, "Clearing query before queued find task starts must prevent tab.find from running")

        // Type and immediately stopFind() (e.g. hideFindBar) before the queued Task runs.
        bar.pill.simulateTyping("xyz")
        bar.stopFind()
        await Task.yield()
        await Task.yield()
        #expect(tab.findCalls.isEmpty, "stopFind() before queued find task starts must prevent tab.find from running")
    }

    @Test func staleLiveResultBeforeQueuedFindStartsDoesNotDropNewSearchCount() async {
        let tab = FindSpyTab()
        let bar = FindBarView(frame: NSRect(x: 0, y: 0, width: 260, height: 32))
        bar.tab = tab
        tab.nextFindResult = BrowserFindResult(matchFound: true, matchCount: 5, currentIndex: 1)

        // Queue a new search; before its Task begins, an older search delivers a stale count via onFindResult.
        bar.pill.simulateTyping("new")
        tab.onFindResult?(BrowserFindResult(matchFound: true, matchCount: 99, currentIndex: 1))
        await Task.yield()
        await Task.yield()
        #expect(bar.pill.countText.contains("5") && !bar.pill.countText.contains("99"),
                "Stale onFindResult before the queued search starts must not suppress or overwrite the new search count")
    }

    // MARK: - Fix 4: VerificationSuggestionController key monitor scope

    @Test func verificationSuggestionOnlyOwnsKeysTargetedAtThisTabsPage() throws {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 640, height: 420), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }
        let tab = FindSpyTab()
        let omnibar = FocusableView(frame: NSRect(x: 0, y: 380, width: 400, height: 32))
        window.contentView?.addSubview(tab.contentView)
        window.contentView?.addSubview(omnibar)

        func keyDown(in targetWindow: NSWindow, keyCode: UInt16 = 125) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: targetWindow.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: keyCode
            ))
        }

        // Omnibar focused in main window -> NOT owned by suggestion controller.
        window.makeFirstResponder(omnibar)
        #expect(!VerificationSuggestionController.ownsKeyboardEvent(try keyDown(in: window), in: window, tab: tab))

        // Page content focused in main window -> owned.
        window.makeFirstResponder(tab.contentView)
        #expect(VerificationSuggestionController.ownsKeyboardEvent(try keyDown(in: window), in: window, tab: tab))

        // Child NSPanel (e.g. Command Palette / GlassMenu / PageInfo) -> NEVER owned!
        let palettePanel = NSPanel(contentRect: NSRect(x: 140, y: 140, width: 320, height: 220),
                                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        palettePanel.isReleasedWhenClosed = false
        window.addChildWindow(palettePanel, ordered: .above)
        palettePanel.orderFrontRegardless()
        defer {
            window.removeChildWindow(palettePanel)
            palettePanel.closeAfterTest()
        }
        #expect(!VerificationSuggestionController.ownsKeyboardEvent(try keyDown(in: palettePanel), in: window, tab: tab))
    }
}
