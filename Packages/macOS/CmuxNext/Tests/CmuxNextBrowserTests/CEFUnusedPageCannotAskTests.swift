import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// Cmd-W on a Chromium tab waits for its page (`BrowserUserClosing`): the page may ask "Leave site?". Chromium shows
/// that question only to a document that has had user activation (Blink drops the dialog otherwise: "Blocked attempt to
/// show a 'beforeunload' confirmation panel for a frame that never had a user gesture since its load"), so a page the
/// host gave no input cannot ask, and its tab need not stay on screen for the page's round trip (2026-12-07: a pane's
/// last tab kept its pane 20 refreshes after the key). `CEFTab.userCloseCanAsk` is the host's answer: false only while
/// nothing it knows of may have activated the page.
extension CEFSparePageSuites {
    @MainActor @Suite struct CEFUnusedPageCannotAskTests {
        typealias Fixture = CEFSparePageSuites.CEFSparePageTests

        /// What the host does to the page of browser 10.
        enum Input: String, CaseIterable, Sendable {
            case mousePress, mouseRelease, keyThePageGets, agentDrives, filesDroppedOnIt, devToolsInput
        }

        /// A page nobody used cannot ask. The close's own key changes nothing: the host keeps Cmd-W, Chromium never
        /// gets it. Neither does a DevTools call of the host that is no input.
        @Test func aPageTheHostGaveNoInputCannotAsk() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (_, tab, _) = try Fixture.liveHost(runtime)
            #expect(!tab.userCloseCanAsk)
            runtime.windowRequests.linkClicks.recordKey(on: 10, delivered: false, byPerson: true)
            #expect(!tab.userCloseCanAsk, "a key the host kept counted as the page's input")
            runtime.postDevTools(10, method: "Page.bringToFront", params: [:])
            #expect(!tab.userCloseCanAsk, "a DevTools call that is no input counted as one")
        }

        @Test(arguments: Input.allCases) func aPageTheHostGaveInputCanAsk(_ input: Input) throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (_, tab, _) = try Fixture.liveHost(runtime)
            try #require(!tab.userCloseCanAsk)
            let clicks = runtime.windowRequests.linkClicks
            switch input {
            case .mousePress: clicks.record(.leftMouseDown, on: 10, button: 0, flags: [], timestamp: 1, byPerson: true)
            case .mouseRelease: clicks.record(.leftMouseUp, on: 10, button: 0, flags: [], timestamp: 1, byPerson: true)
            case .keyThePageGets: clicks.recordKey(on: 10, delivered: true, byPerson: true)
            case .agentDrives: tab.markAgentDriven()
            case .filesDroppedOnIt: runtime.handle(.pageDragEnter(browser: 10, pathsJSON: "[]"))
            case .devToolsInput: runtime.postDevTools(10, method: "Input.insertText", params: ["text": "a"])
            }
            #expect(tab.userCloseCanAsk, "after \(input.rawValue) the page may have user activation: its question can show")
        }

        /// Input on another page is not this page's.
        @Test func inputOnAnotherPageLeavesThisOneUnable() throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (_, tab, _) = try Fixture.liveHost(runtime)
            runtime.windowRequests.linkClicks.record(.leftMouseDown, on: 11, button: 0, flags: [], timestamp: 1, byPerson: true)
            runtime.windowRequests.linkClicks.recordKey(on: 11, delivered: true, byPerson: true)
            #expect(!tab.userCloseCanAsk)
        }
    }
}
