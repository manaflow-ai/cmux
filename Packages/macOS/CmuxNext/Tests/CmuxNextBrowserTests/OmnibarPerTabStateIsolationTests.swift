import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

@MainActor @Suite(.serialized) struct OmnibarPerTabStateIsolationTests {
    private static func makeOwnRow() -> NewTabOmnibarRow {
        NewTabOmnibarRow.paneField(
            key: "pane-field-test",
            cardClip: NSView(),
            suggestions: { _ in OmniboxSuggestionEngine() },
            history: nil,
            open: { _, _ in },
            focusPage: {}
        )
    }

    private static func type(_ text: String, in bar: AddressBarView) {
        bar.controller.send(.focusGained(.keyboard))
        bar.controller.send(.fieldChanged(.init(text: text, selection: NSRange(location: text.utf16.count, length: 0)), .insert))
    }

    @Test func paneOwnOmnibarStatesIsolateTypingPerTabAndDropClosedTabs() {
        let states = PaneOwnOmnibarStates()
        let row = Self.makeOwnRow()
        let bar = row.chrome.addressBar

        states.bindNewRow(row, to: "tab-1")
        Self.type("terminal one query", in: bar)
        #expect(bar.displayedText == "terminal one query")

        // Switch from tab-1 -> tab-2: tab-2 must start completely clean, not inherit tab-1's typing.
        states.switchTab(from: "tab-1", to: "tab-2", standsInForNext: false, liveTabKeys: ["tab-1", "tab-2"], row: row)
        #expect(row.key == "tab-2")
        #expect(bar.displayedText.isEmpty, "tab-2 must not inherit tab-1's compact omnibar text: \(bar.displayedText)")
        #expect(!bar.isEditing)
        #expect(states.savedState(for: "tab-1")?.retainedText == "terminal one query")

        // Type in tab-2 and switch back to tab-1: each tab restores its exact own text.
        Self.type("chat two query", in: bar)
        states.switchTab(from: "tab-2", to: "tab-1", standsInForNext: false, liveTabKeys: ["tab-1", "tab-2"], row: row)
        #expect(bar.displayedText == "terminal one query")
        #expect(states.savedState(for: "tab-2")?.retainedText == "chat two query")

        // Closing tab-1 while switching to tab-2 must drop tab-1's saved state and show tab-2's text.
        states.switchTab(from: "tab-1", to: "tab-2", standsInForNext: false, liveTabKeys: ["tab-2"], row: row)
        #expect(states.savedState(for: "tab-1") == nil)
        #expect(bar.displayedText == "chat two query")
    }

    @Test func paneOwnOmnibarStatesKeepLiveTypingAcrossStandInReplacement() {
        let states = PaneOwnOmnibarStates()
        let row = Self.makeOwnRow()
        let bar = row.chrome.addressBar

        states.bindNewRow(row, to: "pending_tab_1")
        Self.type("still typing", in: bar)

        states.switchTab(from: "pending_tab_1", to: "real_tab_1", standsInForNext: true, liveTabKeys: ["real_tab_1"], row: row)
        #expect(row.key == "real_tab_1")
        #expect(states.boundTabKey == "real_tab_1")
        #expect(bar.isEditing, "stand-in replacement for the same tab must keep live editing active")
        #expect(bar.displayedText == "still typing")

        // Switching away to a different tab afterwards saves under real_tab_1.
        states.switchTab(from: "real_tab_1", to: "other_tab", standsInForNext: false, liveTabKeys: ["real_tab_1", "other_tab"], row: row)
        #expect(bar.displayedText.isEmpty)
        #expect(states.savedState(for: "real_tab_1")?.retainedText == "still typing")
    }

    @Test func paneOwnOmnibarStatesHideClearsGoneTabImmediately() {
        let states = PaneOwnOmnibarStates()
        let row = Self.makeOwnRow()
        let bar = row.chrome.addressBar

        states.bindNewRow(row, to: "gone-tab")
        Self.type("orphan text", in: bar)
        states.hide(row: row, currentTabKey: nil, liveTabKeys: [], deferKeyboardResign: true)
        #expect(bar.displayedText.isEmpty, "hiding a gone tab must wipe the compact field immediately")
        #expect(states.boundTabKey == nil)
        #expect(states.savedState(for: "gone-tab") == nil)
    }

    @Test func newTabOmnibarStateStoreIsolatesRecycledAndRekeyedNewTabs() {
        let store = NewTabOmnibarStateStore<String>()
        let ws1Tab = "local:nt-ws1"
        let ws2Tab = "local:nt-ws2"
        let pendingTab = "local:pending-nt"
        let realTab = "local:real-nt"

        let actions = NewTabOmnibarRow.Actions(open: { _, _ in }, focusPage: {}, press: { _, _ in }, extensions: { nil })
        let row = NewTabOmnibarRow(key: "nt-ws1", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, actions: actions)
        row.machine = "local"
        Self.type("workspace 1 search", in: row.chrome.addressBar)

        // Stealing the New Tab view for another workspace saves ws1Tab and resets the row spotless.
        store.saveAndReset(row: row, for: ws1Tab)
        #expect(row.key.isEmpty)
        #expect(row.chrome.addressBar.displayedText.isEmpty)
        #expect(!row.chrome.addressBar.isEditing)
        #expect(store.snapshot(for: ws1Tab)?.omnibar.retainedText == "workspace 1 search")

        // A New Tab in workspace 2 starts empty; returning to workspace 1 restores and consumes its exact text.
        store.restoreIfSaved(row, for: ws2Tab)
        #expect(row.chrome.addressBar.displayedText.isEmpty)
        let freshForWs1 = NewTabOmnibarRow(key: "nt-ws1", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, actions: actions)
        store.restoreIfSaved(freshForWs1, for: ws1Tab)
        #expect(freshForWs1.chrome.addressBar.displayedText == "workspace 1 search")
        #expect(store.snapshot(for: ws1Tab) == nil, "restoring consumes the snapshot so clearing later never resurrects deleted text")

        // Provisional -> daemon rekey migrates both saved state and live row key in place.
        let pendingRow = NewTabOmnibarRow(key: "pending-nt", cardClip: NSView(), suggestions: { _ in OmniboxSuggestionEngine() }, history: nil, actions: actions)
        Self.type("typing during create", in: pendingRow.chrome.addressBar)
        store.saveAndReset(row: pendingRow, for: pendingTab)
        pendingRow.key = "pending-nt"
        store.rekey(from: pendingTab, to: realTab, oldTabKey: "pending-nt", newTabKey: "real-nt", row: pendingRow)
        #expect(pendingRow.key == "real-nt")
        #expect(store.snapshot(for: pendingTab) == nil)
        #expect(store.snapshot(for: realTab)?.omnibar.retainedText == "typing during create")

        // Closing the tab releases its saved state.
        store.release(realTab)
        #expect(store.snapshot(for: realTab) == nil)
    }

    @Test func cleanTabSwitchDoesNotAllocateLiveKeysOrReapplyChrome() {
        let states = PaneOwnOmnibarStates()
        let row = Self.makeOwnRow()
        let bar = row.chrome.addressBar
        states.bindNewRow(row, to: "tab-1")

        var liveKeysComputed = 0
        var chromeUpdates = 0
        bar.benchProbe = { mark in
            if mark == "chrome.update" { chromeUpdates += 1 }
        }
        let writesBefore = bar.controller.applier.textWrites

        states.switchTab(from: "tab-1", to: "tab-2", standsInForNext: false, liveTabKeys: {
            liveKeysComputed += 1
            return ["tab-1", "tab-2"]
        }(), row: row)

        #expect(liveKeysComputed == 0, "clean tab switch must not allocate or scan live tab keys")
        #expect(chromeUpdates == 0, "clean tab switch must not redundantly repaint chrome")
        #expect(bar.controller.applier.textWrites == writesBefore)
    }

    @Test func httpsToHttpsRestoreAvoidsSecurityFlapWhileBlankResetsSecurity() {
        let bar = AddressBarView()
        let aURL = URL(string: "https://alpha.example")!
        let bURL = URL(string: "https://beta.example")!
        bar.update(url: aURL, security: .secure)
        #expect(bar.security == .secure)

        var chromeUpdates = 0
        bar.benchProbe = { mark in
            if mark == "chrome.update" { chromeUpdates += 1 }
        }
        bar.restore(OmnibarState(pageURL: bURL))
        #expect(bar.security == .secure, "HTTPS -> HTTPS restore keeps .secure so render() skips a duplicate updateChrome()")
        bar.update(url: bURL, security: .secure)
        #expect(chromeUpdates == 1, "HTTPS -> HTTPS restore + update must run updateChrome() at most once, got \(chromeUpdates)")

        // Blank restore (awaitNewTab / release / reset) must clear security immediately.
        bar.restore(OmnibarState())
        #expect(bar.security == .none)
    }
}
