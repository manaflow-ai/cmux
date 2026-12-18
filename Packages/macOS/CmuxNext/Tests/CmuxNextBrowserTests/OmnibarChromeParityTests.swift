import AppKit
@testable import CmuxNextBrowser
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing

/// Chrome omnibox parity (Lawrence 2026-10-19, u2573; PARITY.md in the
/// omnibar-chrome-parity worktree): Enter hands the keyboard to the page,
/// typing during page loads never flashes or loses keys, and the address
/// rules match Chromium's `AutocompleteInput` / `url_fixer`.
@MainActor
@Suite(.closesItsWindows, .inTreePagesOff)
struct OmnibarChromeParityTests {
    // MARK: Fixtures

    private func chrome(url: String = "https://example.com/") -> (BrowserChromeView, MockBrowserTab, NSWindow) {
        let engine = MockBrowserEngine()
        let tab = engine.makeMockTab(BrowserTabConfiguration(initialURL: URL(string: url)))
        let chrome = BrowserChromeView(tab: tab)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        chrome.frame = window.contentView!.bounds
        chrome.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(chrome)
        chrome.layoutSubtreeIfNeeded()
        chrome.addressBar.update(url: URL(string: url), security: .none)
        return (chrome, tab, window)
    }

    private func bar() -> (AddressBarView, NSWindow) {
        let bar = AddressBarView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        bar.frame = NSRect(x: 10, y: 20, width: 600, height: 34)
        window.contentView!.addSubview(bar)
        bar.update(url: URL(string: "https://example.com/"), security: .none)
        return (bar, window)
    }

    private func reduce(_ state: OmnibarState, _ inputs: [OmnibarInput]) -> (OmnibarState, [OmnibarEffect]) {
        var state = state
        var effects: [OmnibarEffect] = []
        for input in inputs {
            let step = OmnibarReducer.reduce(state, input, resolver: OmniboxResolver())
            state = step.state
            effects += step.effects
        }
        return (state, effects)
    }

    private func typed(_ text: String, focus: Bool = true) -> [OmnibarInput] {
        var inputs: [OmnibarInput] = focus ? [.focusGained(.keyboard)] : []
        var current = ""
        for character in text {
            current.append(character)
            inputs.append(.fieldChanged(.init(text: current, selection: NSRange(location: current.utf16.count, length: 0)), .insert))
        }
        return inputs
    }

    // MARK: Enter gives the keyboard to the page

    /// Chrome: after Enter the omnibox gives up focus and the page has it
    /// (`OmniboxEditModel::OpenMatch` → `LocationBarView::OnOmniboxBlurred`).
    @Test(arguments: ["example.org", "swift testing macros", "localhost:3000"])
    func enterLoadsAndHandsFocusToThePage(_ text: String) throws {
        let (chrome, tab, window) = chrome()
        defer { window.closeTestWindowAndOverlay() }
        var returned = 0
        // The App's focus coordinator moves the responder; here the request is what counts.
        chrome.onReturnFocusToPage = { returned += 1 }
        #expect(chrome.addressBar.debugTypeAndCommit(text))
        #expect(returned == 1, "Enter returns the keyboard to the page exactly once")
        #expect(!chrome.addressBar.isEditing)
        let loads = tab.commands.compactMap { command -> URL? in
            if case .load(let url) = command { return url }
            return nil
        }
        #expect(loads.count == 2, "the initial page, then the typed one")
    }

    /// Foreground commits end editing and hand focus to the page; background-tab
    /// opens (`Cmd-Return`, `Option-Shift-Return`) leave focus, text and popup
    /// intact (Chromium `OmniboxEditModel::OpenMatch`).
    @Test func foregroundCommitsReturnFocusAndBackgroundKeepsSession() throws {
        for disposition: OmnibarDisposition in [.currentTab, .newForegroundTab, .newWindow] {
            let (chrome, _, window) = chrome()
            defer { window.closeTestWindowAndOverlay() }
            var returned = 0
            chrome.onReturnFocusToPage = { returned += 1 }
            chrome.onOpenURL = { _, _ in }
            #expect(chrome.addressBar.debugTypeAndCommit("example.org", commit: false))
            #expect(chrome.addressBar.commit(disposition))
            #expect(returned == 1, "\(disposition): focus returns to the page")
            #expect(!chrome.addressBar.isEditing)
        }

        let (chrome, _, window) = chrome()
        defer { window.closeTestWindowAndOverlay() }
        var returned = 0
        var opened: [(URL, OmnibarDisposition)] = []
        chrome.onReturnFocusToPage = { returned += 1 }
        chrome.onOpenURL = { opened.append(($0, $1)) }
        #expect(chrome.addressBar.debugTypeAndCommit("gmail.com", commit: false))
        let rows = [BrowserSuggestion(kind: .navigate, title: "gmail.com", detail: "", url: try #require(URL(string: "https://gmail.com")), score: 1000)]
        chrome.addressBar.controller.send(.suggestions(generation: chrome.addressBar.state.generation, rows: rows))
        #expect(chrome.addressBar.commit(.newBackgroundTab))
        #expect(returned == 0, "Cmd-Return keeps keyboard focus in the omnibar")
        #expect(chrome.addressBar.isEditing)
        #expect(chrome.addressBar.displayedText == "gmail.com")
        #expect(chrome.addressBar.isShowingSuggestions)
        #expect(opened.count == 1 && opened[0].0.absoluteString == "https://gmail.com" && opened[0].1 == .newBackgroundTab)
    }

    /// Blurring after typing an inline-completed URL keeps the visible text
    /// (including the completed suffix) instead of truncating it back to the
    /// partial prefix.
    @Test func blurAfterBackgroundCommitRetainsInlineCompletedText() throws {
        let gmail = try #require(URL(string: "https://gmail.com"))
        var row = BrowserSuggestion(kind: .history, title: "Gmail", detail: "gmail.com", url: gmail, score: 900)
        row.inlineCompletable = true
        let (focused, _) = reduce(OmnibarState(), typed("gmail.co"))
        let (completed, _) = reduce(focused, [.suggestions(generation: focused.generation, rows: [row])])
        #expect(completed.fieldText == "gmail.com")
        let (afterCmdEnter, effects) = reduce(completed, [.key(.enter(.newBackgroundTab))])
        #expect(effects.contains(.openedInBackground(gmail)))
        #expect(afterCmdEnter.hasFocus && afterCmdEnter.fieldText == "gmail.com" && afterCmdEnter.isPopupOpen)
        let (blurred, _) = reduce(afterCmdEnter, [.focusLost])
        #expect(blurred.fieldText == "gmail.com")
    }

    /// Chromium `ComputeOpenDispositionFromModifiersAndLogToUma`: Option-Shift-Return
    /// opens a background tab, not a foreground tab.
    @Test func modifierDispositionsMatchChromium() {
        #expect(OmnibarInput.Disposition([]) == .currentTab)
        #expect(OmnibarInput.Disposition([.command]) == .newBackgroundTab)
        #expect(OmnibarInput.Disposition([.command, .shift]) == .newForegroundTab)
        #expect(OmnibarInput.Disposition([.option]) == .newForegroundTab)
        #expect(OmnibarInput.Disposition([.option, .shift]) == .newBackgroundTab)
        #expect(OmnibarInput.Disposition([.shift]) == .newWindow)
    }

    /// Reload, Back and Forward revert uncommitted omnibar edits and close the
    /// popup (`LocationBarView::Revert`), even when the page URL does not change.
    @Test func reloadBackAndForwardRevertOmnibarEdits() throws {
        for command: BrowserChromeCommand in [.reload, .goBack, .goForward] {
            let (chrome, _, window) = chrome()
            defer { window.closeTestWindowAndOverlay() }
            #expect(chrome.addressBar.debugTypeAndCommit("draft.example", commit: false))
            let rows = [BrowserSuggestion(kind: .navigate, title: "draft.example", detail: "", url: try #require(URL(string: "https://draft.example")), score: 1000)]
            chrome.addressBar.controller.send(.suggestions(generation: chrome.addressBar.state.generation, rows: rows))
            #expect(chrome.addressBar.isShowingSuggestions)
            chrome.perform(command)
            #expect(!chrome.addressBar.isShowingSuggestions)
            #expect(chrome.addressBar.displayedText == "example.com")
        }
    }

    /// PageUp/PageDown jump to the ends, Tab wraps inside an open popup, and
    /// Down reopens suggestions after Escape closed the popup.
    @Test func popupNavigationMatchesChromium() throws {
        let rows = (0..<3).map {
            BrowserSuggestion(kind: .search, title: "q \($0)", detail: "", url: URL(string: "https://example.com/\($0)")!, score: 1)
        }
        let (edited, _) = reduce(OmnibarState(), typed("q"))
        let (open, _) = reduce(edited, [.suggestions(generation: edited.generation, rows: rows)])
        let (end, _) = reduce(open, [.key(.pageDown)])
        #expect(end.popup.selected == 2)
        let (wrapped, _) = reduce(end, [.key(.tab)])
        #expect(wrapped.popup.selected == 0)
        let (backWrapped, _) = reduce(wrapped, [.key(.backTab)])
        #expect(backWrapped.popup.selected == 2)
        let (first, _) = reduce(backWrapped, [.key(.pageUp)])
        #expect(first.popup.selected == 0)
        let (closed, _) = reduce(first, [.key(.escape)])
        #expect(!closed.isPopupOpen && closed.phase == .editing)
        let (reopened, reopenEffects) = reduce(closed, [.key(.down)])
        #expect(reopened.generation > closed.generation)
        #expect(reopenEffects.contains { if case .query = $0 { true } else { false } })
    }

    /// Chromium `SanitizeTextForPaste`: wrapped URLs join without spaces, prose
    /// keeps spaces, ends trim, and leading `javascript:` schemes are stripped.
    @Test func pasteSanitizationMatchesChromium() {
        #expect(OmnibarRules.sanitizedForPaste("https://example.com/very-long-\npath/to/page") == "https://example.com/very-long-path/to/page")
        #expect(OmnibarRules.sanitizedForPaste("  https://example.com/a\r\n  /b  ") == "https://example.com/a/b")
        #expect(OmnibarRules.sanitizedForPaste("hello world\nfoo bar") == "hello world foo bar")
        #expect(OmnibarRules.sanitizedForPaste("   \n  ") == " ")
        #expect(OmnibarRules.sanitizedForPaste("JavaScript: javascript:alert(1)") == "alert(1)")
        #expect(OmnibarRules.sanitizedForPaste("java\nscript:alert(1)") == "alert(1)")
        #expect(OmnibarRules.sanitizedForPaste("java\tscript:alert(1)") == "alert(1)")
    }

    /// Middle-clicking a suggestion row opens a background tab (Shift: foreground),
    /// and releasing outside the row cancels the click.
    @Test func suggestionRowMiddleClickAndReleaseCancel() throws {
        let row = SuggestionRowView(suggestion: BrowserSuggestion(kind: .history, title: "Example", detail: "", url: try #require(URL(string: "https://example.com")), score: 1))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        defer { window.closeTestWindowAndOverlay() }
        row.frame = NSRect(x: 10, y: 10, width: 300, height: 28)
        window.contentView!.addSubview(row)
        var picked: [OmnibarInput.Disposition] = []
        row.onClick = { picked.append($0) }
        let inside = row.convert(NSPoint(x: 20, y: 14), to: nil)
        let outside = row.convert(NSPoint(x: 20, y: 80), to: nil)
        let leftOut = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: outside, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        row.mouseUp(with: leftOut)
        #expect(picked.isEmpty, "dragging off a row cancels the click")
        #expect(row.clickDisposition(atWindowPoint: outside, flags: [], button: 2) == nil)
        #expect(row.clickDisposition(atWindowPoint: inside, flags: [], button: 2) == .newBackgroundTab)
        #expect(row.clickDisposition(atWindowPoint: inside, flags: [.shift], button: 2) == .newForegroundTab)
        #expect(row.clickDisposition(atWindowPoint: inside, flags: [.command], button: 0) == .newBackgroundTab)
        #expect(row.clickDisposition(atWindowPoint: inside, flags: [.option, .shift], button: 0) == .newBackgroundTab)
    }

    /// Background commits inside a search-engine or extension keyword session keep
    /// the keyword session open; Control-Enter on an arrowed search row adds `.com`.
    @Test func keywordBackgroundOpenAndArrowedControlEnter() throws {
        var resolver = OmniboxResolver()
        resolver.keywords = OmnibarKeyword.searchEngines(default: resolver.searchEngine)
        var state = OmnibarState()
        for input in typed("youtube.com") + [.key(.tab)] + typed("lofi", focus: false) {
            state = OmnibarReducer.reduce(state, input, resolver: resolver).state
        }
        let bg = OmnibarReducer.reduce(state, .key(.enter(.newBackgroundTab)), resolver: resolver)
        #expect(bg.state.keyword?.searchEngine?.id == "youtube")
        #expect(bg.state.hasFocus && bg.state.fieldText == "lofi")
        #expect(bg.effects.contains(.openedInBackground(try #require(URL(string: "https://www.youtube.com/results?search_query=lofi")))))

        let rows = [
            BrowserSuggestion(kind: .search, title: "red", detail: "", url: try #require(URL(string: "https://www.google.com/search?q=red")), score: 1000),
            BrowserSuggestion(kind: .search, title: "reddit", detail: "", url: try #require(URL(string: "https://www.google.com/search?q=reddit")), score: 900),
        ]
        let (s1, _) = reduce(OmnibarState(), typed("red"))
        let (s2, _) = reduce(s1, [.suggestions(generation: s1.generation, rows: rows), .key(.down)])
        let (_, ctrlEffects) = reduce(s2, [.key(.enterAddingTLD(.currentTab))])
        #expect(ctrlEffects.contains(.ended(.commit(try #require(URL(string: "https://www.reddit.com"))))))
    }

    // MARK: Typing during loads

    /// Chrome never rewrites the text the user is typing: a page that
    /// commits, redirects or finishes while keys arrive changes nothing the
    /// user sees, and the field is written zero times (no flash).
    @Test func typingWhileThePageNavigatesNeverRewritesTheField() throws {
        let (bar, window) = bar()
        defer { window.closeTestWindowAndOverlay() }
        bar.focus()
        let writesBefore = bar.controller.applier.textWrites
        let text = "github.com/manaflow-ai/cmux"
        var typedSoFar = ""
        for (index, character) in text.enumerated() {
            let editor = try #require(bar.field.currentEditor() as? NSTextView)
            editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
            typedSoFar.append(character)
            // The page keeps navigating underneath (commit, redirect, finish).
            bar.update(url: URL(string: "https://example.com/page\(index)"), security: index.isMultiple(of: 2) ? .secure : .none)
            #expect(editor.string == typedSoFar, "after \(typedSoFar.count) keys")
            #expect(bar.state.phase == .editing)
        }
        // Typing never needs a field write: the field editor already holds each key.
        #expect(bar.controller.applier.textWrites == writesBefore)
    }

    @Test func previewFollowsTheHighlightedRowsLoadedIcon() async throws {
        let (bar, window) = bar()
        defer { window.closeTestWindowAndOverlay() }
        let url = try #require(URL(string: "https://example.com/"))
        let page = BrowserSuggestion(kind: .history, title: "Example", detail: "", url: url, score: 1)
        let search = BrowserSuggestion(kind: .search, title: "example", detail: "", url: url, score: 0)
        var requests = 0
        bar.rowFavicon = { _, _ in
            requests += 1
            return NSImage(size: NSSize(width: 32, height: 32))
        }
        var state = reduce(OmnibarState(), typed("example")).0
        state.popup.rows = [page, search]
        state.popup.selected = 0
        state.popup.source = .keyboard
        let presentation = OmnibarPresentation(state)
        #expect(presentation.chip == .input(symbol: "globe"))
        bar.chip.indicator = PageInfoIndicator(symbol: "globe", isTriggerable: false)
        bar.showRows(presentation.rows, highlighted: presentation.highlighted)
        let row = try #require(bar.panel.rowViews.first)
        let icon = try #require(bar.chip.subviews.compactMap { $0 as? NSImageView }.first)
        bar.layoutSubtreeIfNeeded()
        let frame = icon.frame
        await row.faviconTask?.value
        let favicon = try #require(row.icon.image)
        #expect(row.showsFavicon)
        #expect(icon.image === favicon)
        bar.chip.repaintInk()
        #expect(icon.contentTintColor == nil)
        bar.layoutSubtreeIfNeeded()
        #expect(icon.frame == frame)

        // A search row keeps its magnifier: only a globe takes a site icon.
        state = reduce(state, [.key(.down)]).0
        #expect(OmnibarPresentation(state).chip == .input(symbol: PageInfoIndicator.searchSymbol))
        bar.chip.indicator = PageInfoIndicator(symbol: PageInfoIndicator.searchSymbol, isTriggerable: false)
        bar.highlightRow(state.popup.highlighted)
        #expect(icon.image !== favicon)
        #expect(icon.contentTintColor != nil)
        bar.chip.indicator = PageInfoIndicator(symbol: "globe", isTriggerable: false)
        state = reduce(state, [
            .rowHover(row: 0, pointer: CGPoint(x: 10, y: 10)),
            .rowHover(row: 0, pointer: CGPoint(x: 20, y: 10)),
        ]).0
        bar.highlightRow(state.popup.highlighted)
        #expect(icon.image === favicon)
        bar.highlightRow(nil)
        #expect(icon.image !== favicon)
        bar.highlightRow(0)
        bar.showRows([search], highlighted: 0)
        #expect(icon.image !== favicon)
        #expect(requests == 1)
    }

    /// The suggestion card keeps its row views while the user types: rows
    /// change their text in place (Chromium `OmniboxResultView::SetMatch`),
    /// they are not torn down and rebuilt per keystroke.
    @Test func theCardReusesItsRowsWhileTyping() throws {
        let (bar, window) = bar()
        defer { window.closeTestWindowAndOverlay() }
        let panel = bar.panel
        let url = URL(string: "https://example.com/")!
        for keystroke in 1...20 {
            let typed = String(repeating: "e", count: keystroke)
            let rows = (0..<4).map { BrowserSuggestion(kind: .history, title: "\(typed) \($0)", detail: "", url: url, score: 1) }
            panel.show(rows, highlighted: 0, at: bar, pane: window.contentView!, in: window)
            #expect(panel.rowViews.count == 4)
            // A page row reads its title and host (SuggestionRowView.shownDetail).
            #expect(panel.rowViews.first?.accessibilityLabel() == "\(typed) 0, example.com")
        }
        #expect(panel.rowViewsMade == 4, "20 keystrokes with 4 rows make 4 row views, not 80")
        panel.dismiss()
    }

    /// Chrome keeps a failed address in the omnibox with its error page;
    /// WebKit moves its URL back to the previous page, which made the bar
    /// say `example.com` over "Can't open this page" for `devbox:8080`.
    @Test func aFailedLoadKeepsItsAddressInTheBar() throws {
        let tab = MockBrowserEngine().makeMockTab(BrowserTabConfiguration(initialURL: URL(string: "https://example.com/")))
        let failing = try #require(URL(string: "http://devbox:8080"))
        let id = tab.makeNavigationID()
        tab.simulate(.started(id, url: failing))
        #expect(BrowserChromeView.omnibarURL(for: tab.state) == failing, "the pending typed address shows while it loads")
        // WebKit's URL KVO moves back to the committed page, then the failure arrives.
        tab.simulate(.urlChanged(URL(string: "https://example.com/")))
        tab.simulate(.failed(id, BrowserLoadError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost,
                                                  message: "A server with the specified hostname could not be found.", failingURL: failing)))
        #expect(BrowserChromeView.omnibarURL(for: tab.state) == failing)
        // The next successful load shows its own address.
        tab.load(URL(string: "https://example.org/")!)
        #expect(BrowserChromeView.omnibarURL(for: tab.state)?.absoluteString == "https://example.org/")
    }

    // MARK: Ctrl-Enter

    /// Chrome: Control-Enter adds `www.` and `.com` to a bare word
    /// (`AutocompleteInput` desired TLD).
    @Test(arguments: [
        ("example", "https://www.example.com"),
        ("google/maps", "https://www.google.com/maps"),
        ("www.example", "https://www.example.com"),
    ])
    func controlEnterAddsWWWAndCom(_ text: String, _ expected: String) {
        let (state, effects) = reduce(OmnibarState(), typed(text) + [.key(.enterAddingTLD(.currentTab))])
        #expect(effects.contains(.ended(.commit(URL(string: expected)!))))
        #expect(!state.hasFocus)
    }

    /// Text that already has a host with a TLD loads as typed.
    @Test func controlEnterLeavesAFullHostAlone() {
        let (_, effects) = reduce(OmnibarState(), typed("example.org") + [.key(.enterAddingTLD(.currentTab))])
        #expect(effects.contains(.ended(.commit(URL(string: "https://example.org")!))))
    }

    // MARK: URL or search (Chromium AutocompleteInput / url_fixer)

    /// Private, link-local and intranet addresses, and single-label hosts,
    /// load over http: Chrome never upgrades them to https (HTTPS-Upgrades
    /// exempts non-unique hosts), and a dev server or router has no TLS.
    @Test(arguments: [
        ("192.168.1.20:3000", "http://192.168.1.20:3000"),
        ("10.0.0.5", "http://10.0.0.5"),
        ("100.89.225.106:18765/status", "http://100.89.225.106:18765/status"),
        ("172.16.4.2/admin", "http://172.16.4.2/admin"),
        ("devbox:8080", "http://devbox:8080"),
        ("devbox/", "http://devbox/"),
        ("router/setup", "http://router/setup"),
        ("nas.local", "http://nas.local"),
        ("grafana.internal:3000/d/abc", "http://grafana.internal:3000/d/abc"),
        ("[fd00::1]:8080", "http://[fd00::1]:8080"),
    ])
    func intranetAddressesLoadOverHTTP(_ text: String, _ expected: String) throws {
        let url = try #require(BrowserURLResolver().url(for: text))
        #expect(url.absoluteString == expected)
    }

    /// Public hosts keep https, loopback keeps http, a bare word searches.
    @Test func publicHostsAndSearchesAreUnchanged() {
        let resolver = BrowserURLResolver()
        #expect(resolver.url(for: "example.com")?.absoluteString == "https://example.com")
        #expect(resolver.url(for: "8.8.8.8")?.absoluteString == "https://8.8.8.8")
        #expect(resolver.url(for: "localhost:3000")?.absoluteString == "http://localhost:3000")
        #expect(resolver.url(for: "devbox") == nil)
        #expect(resolver.url(for: "swift testing") == nil)
    }

    /// `cmux://stashed` loads (the App opens the Stashed Tabs page); any other `cmux:` link searches.
    @Test func onlyCmuxAppPagesLoadFromTheCmuxScheme() {
        let resolver = BrowserURLResolver()
        #expect(resolver.url(for: "cmux://stashed")?.absoluteString == "cmux://stashed")
        #expect(resolver.url(for: "CMUX://Stashed/?q=1")?.absoluteString == "cmux://stashed")
        #expect(resolver.url(for: "cmux://tab/tab_0123") == nil)
        #expect(resolver.url(for: "cmux:stashed") == nil)
    }

    /// A leading `?` forces a search (Chrome's "?" prefix), and the `?` is
    /// not part of the query.
    @Test func aLeadingQuestionMarkForcesASearch() throws {
        let destination = try #require(OmniboxResolver().destination(for: "?example.com"))
        guard case .search(let query, _) = destination else {
            Issue.record("\(destination) should be a search")
            return
        }
        #expect(query == "example.com")
    }

    // MARK: Drag the address out

    /// Chrome: dragging the page-info chip drags the page as a link (URL,
    /// title, plain text), so it drops into Finder, Mail or a document.
    @Test func dragOutWritesTheURLTitleAndText() throws {
        let url = URL(string: "https://example.com/a?b=1")!
        let item = BrowserURLDragItem(url: url, title: "Example").pasteboardItem
        #expect(item.string(forType: .URL) == url.absoluteString)
        #expect(item.string(forType: .string) == url.absoluteString)
        #expect(item.string(forType: BrowserURLDragItem.urlNameType) == "Example")
    }
}

private extension NSWindow {
    /// A test's teardown for a fixture window: closes it and the overlay panel its
    /// `WindowOverlayHost` keeps (the suggestion card shows there), which closing the window only
    /// orders out (`.closesItsWindows`).
    func closeTestWindowAndOverlay() {
        let panel = WindowOverlayHost.existingHost(for: self)?.panel
        isReleasedWhenClosed = false
        close()
        panel?.close()
    }
}
