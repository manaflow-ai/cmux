import AppKit
@testable import CmuxNextBrowser
import CmuxNextPages
import CmuxNextTestSupport
import Foundation
import Testing

/// Leo, 2026-12-11: "let's get middle clicking opening new tabs working in our built in browser. and i guess command
/// click or whatever as well." Page links already open as Chrome does (`BrowserLinkClickMapping`); Back, Forward and
/// the rows of their history menus now do too: a middle click or Cmd-click opens the entry in a background tab,
/// Cmd-Shift-click in a selected tab, and a plain click still goes there in the tab.
@MainActor @Suite(.serialized, .closesItsWindows) struct BrowserHistoryEntryClickTests {
    static let a = URL(string: "https://a.example/")!
    static let b = URL(string: "https://b.example/")!
    static let c = URL(string: "https://c.example/")!

    @MainActor final class Intents: BrowserTabDelegate {
        var opened: [(URL, BrowserNewTabDisposition)] = []
        func browserTab(_ tab: any BrowserTab, didRequest intent: BrowserTabIntent) {
            if case .openURL(let url, let disposition) = intent { opened.append((url, disposition)) }
        }
    }

    @Test func theRustRuleAnswersChromesDispositions() {
        #expect(BrowserHistoryEntryClick.newTab(flags: [], button: 0, mapping: .chrome) == nil)
        #expect(BrowserHistoryEntryClick.newTab(flags: [], button: 2, mapping: .chrome) == .backgroundTab)
        #expect(BrowserHistoryEntryClick.newTab(flags: .command, button: 0, mapping: .chrome) == .backgroundTab)
        #expect(BrowserHistoryEntryClick.newTab(flags: [.command, .shift], button: 0, mapping: .chrome) == .foregroundTab)
        #expect(BrowserHistoryEntryClick.newTab(flags: [.command, .shift], button: 2, mapping: .chrome) == .foregroundTab)
        #expect(BrowserHistoryEntryClick.newTab(flags: .shift, button: 0, mapping: .chrome) == nil, "Shift alone opens no new window")
        #expect(BrowserHistoryEntryClick.newTab(flags: .option, button: 0, mapping: .chrome) == nil)
        let mine = BrowserLinkClickMapping(cmdClick: .linkPlacement)
        #expect(BrowserHistoryEntryClick.newTab(flags: .command, button: 0, mapping: mine) == .linkPlacement)
    }

    /// A History page row (`history.open`): a middle click or Cmd-click opens a background tab, Shift with
    /// it a selected tab; any other click is no click disposition at all (the restorer's own routing).
    @Test func aHistoryRowOpensAsItsClickAsks() {
        #expect(BrowserHistoryEntryClick.opening(button: 0, command: false, shift: false, mapping: .chrome) == nil)
        #expect(BrowserHistoryEntryClick.opening(button: 0, command: false, shift: true, mapping: .chrome) == nil)
        #expect(BrowserHistoryEntryClick.opening(button: 2, command: false, shift: false, mapping: .chrome) == .backgroundTab)
        #expect(BrowserHistoryEntryClick.opening(button: 0, command: true, shift: false, mapping: .chrome) == .backgroundTab)
        #expect(BrowserHistoryEntryClick.opening(button: 0, command: true, shift: true, mapping: .chrome) == .foregroundTab)
    }

    @Test func aHistoryRowPreservesCustomClickDispositions() {
        let mapping = BrowserLinkClickMapping(cmdClick: .linkPlacement, cmdShiftClick: .newWindow,
                                              middleClick: .foregroundTab)
        #expect(BrowserHistoryEntryClick.opening(button: 0, command: true, shift: false, mapping: mapping) == .linkPlacement)
        #expect(BrowserHistoryEntryClick.opening(button: 0, command: true, shift: true, mapping: mapping) == .newWindow)
        #expect(BrowserHistoryEntryClick.opening(button: 2, command: false, shift: false, mapping: mapping) == .foregroundTab)
    }

    /// A chat link (`AgentPaneNavigation`): a middle click reads as Cmd-click, while Shift-middle reads as
    /// Cmd-Shift-click and opens a foreground tab in the selected browser.
    @Test func aMiddleAndShiftMiddleClickOnAChatLinkUseExpectedTabs() {
        #expect(LinkRouter.opensInBackground(LinkRouter.clickFlags([], button: 2)))
        #expect(!LinkRouter.opensInBackground(LinkRouter.clickFlags([], button: 0)))
        let shiftedMiddleFlags = LinkRouter.clickFlags(.shift, button: 2)
        #expect(shiftedMiddleFlags == [.command, .shift])
        #expect(!LinkRouter.isOtherTarget(shiftedMiddleFlags))
        #expect(!LinkRouter.opensInBackground(shiftedMiddleFlags))
        #expect(BrowserHistoryEntryClick.newTab(flags: shiftedMiddleFlags, button: 2, mapping: .chrome) == .foregroundTab)
    }

    /// A chrome over a tab at b, with a behind it and c ahead.
    static func chrome() -> (BrowserChromeView, MockBrowserTab, Intents, NSWindow) {
        let tab = MockBrowserEngine(kind: .cef).makeMockTab(BrowserTabConfiguration(initialURL: b))
        tab.load(b)
        tab.navigation = BrowserNavigationList(entries: [.init(url: a, title: "A"), .init(url: b, title: "B"), .init(url: c, title: "C")],
                                               current: 1)
        let intents = Intents()
        tab.delegate = intents
        let chrome = BrowserChromeView(tab: tab)
        let window = BrowserChromeTabHooksTests.shown(chrome)
        return (chrome, tab, intents, window)
    }

    @Test func aMiddleOrCommandClickOnBackOrForwardOpensTheEntryInANewTab() {
        let (chrome, tab, intents, window) = Self.chrome()
        defer { window.close(); BrowserPageRetirement(tab: tab, chrome: chrome).retire() }
        #expect(chrome.openHistoryEntryInNewTab(offset: -1, flags: [], button: 2))
        #expect(chrome.openHistoryEntryInNewTab(offset: 1, flags: .command, button: 0))
        #expect(chrome.openHistoryEntryInNewTab(offset: -1, flags: [.command, .shift], button: 0))
        #expect(!chrome.openHistoryEntryInNewTab(offset: -1, flags: .shift, button: 0))
        #expect(intents.opened.map(\.0) == [Self.a, Self.c, Self.a])
        #expect(intents.opened.map(\.1) == [.backgroundTab, .backgroundTab, .foregroundTab])
        #expect(!tab.commands.contains(.goBack) && !tab.commands.contains(.goForward), "the tab itself stays where it is")
    }

    @Test func aPlainClickStillGoesThereInTheTab() {
        let (chrome, tab, intents, window) = Self.chrome()
        defer { window.close(); BrowserPageRetirement(tab: tab, chrome: chrome).retire() }
        #expect(!chrome.openHistoryEntryInNewTab(offset: -1, flags: [], button: 0))
        #expect(!chrome.openHistoryEntryInNewTab(offset: -1, event: nil))
        #expect(intents.opened.isEmpty)
    }

    /// Leo, 2026-12-12: "when right clicking the forward back; we nede to be able to middle click the rows to have that
    /// open in new tabs". A middle release on a highlighted Back menu row opens that entry in a new tab once, and
    /// AppKit running the row afterwards neither opens it again nor moves the tab.
    @Test func aMiddleClickOnAHistoryMenuRowOpensItInANewTab() throws {
        let (chrome, tab, intents, window) = Self.chrome()
        defer { window.close(); BrowserPageRetirement(tab: tab, chrome: chrome).retire() }
        let menu = try #require(chrome.backForwardMenu(forward: false))
        let row = try #require(menu.items.first { $0.tag == -1 })
        let watcher = try #require(menu.delegate as? MenuMiddleClickWatcher)
        watcher.menu(menu, willHighlight: row)
        watcher.middleReleased(flags: [])
        #expect(intents.opened.map(\.0) == [Self.a])
        #expect(intents.opened.map(\.1) == [.backgroundTab])
        #expect(MenuMiddleClickWatcher.middleClickRan(in: menu))
        chrome.goToBackForwardEntry(row)
        #expect(intents.opened.count == 1, "the row opens once")
        #expect(!tab.commands.contains(.goBack), "the tab itself stays where it is")
    }

    /// Cmd-click and Cmd-Shift-click on a history menu row keep the background and selected new tabs.
    @Test func aCommandOrCommandShiftClickOnAHistoryMenuRowStillOpensANewTab() throws {
        let (chrome, _, intents, window) = Self.chrome()
        defer { window.close() }
        let back = try #require(chrome.backForwardMenu(forward: false)?.items.first { $0.tag == -1 })
        let forward = try #require(chrome.backForwardMenu(forward: true)?.items.first { $0.tag == 1 })
        func up(_ flags: NSEvent.ModifierFlags) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: flags, timestamp: 0,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        }
        #expect(chrome.openHistoryEntryInNewTab(offset: back.tag, event: try up(.command)))
        #expect(chrome.openHistoryEntryInNewTab(offset: forward.tag, event: try up([.command, .shift])))
        #expect(!chrome.openHistoryEntryInNewTab(offset: back.tag, event: try up([])), "a plain click goes there in the tab")
        #expect(intents.opened.map(\.0) == [Self.a, Self.c])
        #expect(intents.opened.map(\.1) == [.backgroundTab, .foregroundTab])
    }

    @Test func theBackAndForwardButtonsWireTheirMiddleClick() throws {
        let (chrome, tab, intents, window) = Self.chrome()
        defer { window.close(); BrowserPageRetirement(tab: tab, chrome: chrome).retire() }
        let up = try #require(NSEvent.mouseEvent(with: .otherMouseUp, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        let back = try #require(chrome.backButton.onMiddleClick), forward = try #require(chrome.forwardButton.onMiddleClick)
        back(up)
        forward(up)
        #expect(intents.opened.map(\.0) == [Self.a, Self.c])
        #expect(intents.opened.map(\.1) == [.backgroundTab, .backgroundTab])
    }
}
