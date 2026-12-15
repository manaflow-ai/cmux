import AppKit
@testable import CmuxNextApp
import CmuxNextLayout
import CmuxNextTabs
import Testing

/// The dock never closes by itself (Austin 2026-12-10): its last tab closing leaves it on the empty Dock page, a dock
/// that does close hands the window back to its stage (never the sidebar's first unpinned row), and the empty Dock
/// page offers New Chat and New Terminal and says which keys hide the dock.
@MainActor @Suite
struct DockLastTabCloseTests {
    private func docks(right: String = "ws-dock", hidden: Bool = false) -> WindowDocks {
        var docks = WindowDocks()
        _ = docks.dock(right, at: .right, hidden: hidden)
        return docks
    }

    // MARK: Cmd-W on the last tab

    @Test func theDocksLastTabClosesOnlyThatTabLikeHomes() {
        // `CloseUndoToasts` passes `home: true` for a docked workspace: closing its last tab is a pane close, not
        // Close Workspace; the workspace stays (empty) and shows the empty Dock page.
        let docked = docks().isDocked("ws-dock")
        #expect(TabCloseKind(panes: [(closing: true, empties: true)], home: docked) == .panes)
        #expect(TabCloseKind(panes: [(closing: true, empties: true)], home: docks().isDocked("ws-app")) == .workspace,
                "a sidebar workspace still closes with its last tab")
        #expect(TabCloseKind(panes: [(closing: true, empties: true)], home: docks(hidden: true).isDocked("ws-dock")) == .panes,
                "a hidden dock's last tab (closed from the CLI) keeps the dock too")
    }

    // MARK: A dock that closes returns to the stage

    @Test func closingTheShownDockReturnsToTheStageNotTheFirstUnpinnedRow() {
        let listed = ["ws-pinned", "ws-first-unpinned", "ws-app", "ws-dock"]
        let pick = docks().successor(closing: ["ws-dock"], shown: "ws-dock", previous: "ws-app",
                                     recency: ["ws-dock", "ws-first-unpinned", "ws-app"], listed: listed)
        #expect(pick == "ws-app")
    }

    @Test func withNoStageRecordedTheNewestUsedWorkspaceWins() {
        let pick = docks().successor(closing: ["ws-dock"], shown: "ws-dock", previous: nil,
                                     recency: ["ws-dock", "ws-app"], listed: ["ws-first-unpinned", "ws-app", "ws-dock"])
        #expect(pick == "ws-app")
    }

    @Test func aStageThatClosesTooFallsToTheNextFreeWorkspace() {
        let pick = docks().successor(closing: ["ws-dock", "ws-app"], shown: "ws-dock", previous: "ws-app",
                                     recency: ["ws-app"], listed: ["ws-other", "ws-app", "ws-dock"])
        #expect(pick == "ws-other")
    }

    @Test func anUndockedOrUnshownCloseLeavesTheSidebarRuleInCharge() {
        let listed = ["ws-app", "ws-other", "ws-dock"]
        #expect(docks().successor(closing: ["ws-app"], shown: "ws-app", previous: "ws-app", recency: [], listed: listed) == nil)
        #expect(docks().successor(closing: ["ws-dock"], shown: "ws-app", previous: "ws-app", recency: [], listed: listed) == nil)
        #expect(WindowDocks().successor(closing: ["ws-app"], shown: "ws-app", previous: nil, recency: [], listed: listed) == nil)
    }

    @Test func theDockAloneLeavesNoStage() {
        #expect(docks().successor(closing: ["ws-dock"], shown: "ws-dock", previous: nil, recency: [], listed: ["ws-dock"]) == nil)
    }

    // MARK: The empty Dock page

    @Test func theEmptyDockPageExplainsTheDockOffersAChatOrATerminalAndShowsTheHideShortcut() throws {
        var chats = 0, terminals = 0
        let page = DockEmptyView { choice in if choice == .terminal { terminals += 1 } else if choice == .chat { chats += 1 } }
        page.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        page.hideShortcut = "⌥⌘B"
        page.layoutSubtreeIfNeeded()

        let buttons = Self.all(NSButton.self, in: page).filter { !$0.isHiddenOrHasHiddenAncestor }
        #expect(buttons.map(\.title) == ["New Chat", "New Terminal"], "two choices without a Chief: no docs or dock.json button")
        #expect(buttons.allSatisfy { $0.keyEquivalent.isEmpty }, "no default button: nothing is drawn in the accent color")
        let chat = try #require(buttons.first), terminal = try #require(buttons.last)
        chat.performClick(nil)
        terminal.performClick(nil)
        #expect((chats, terminals) == (1, 1))
        // Return on the page itself opens New Chat.
        let returnKey = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0,
                                                      context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        page.keyDown(with: returnKey)
        #expect(chats == 2)

        let labels = Self.all(NSTextField.self, in: page).filter { !$0.isHidden }.map(\.stringValue)
        #expect(labels.contains("Dock"))
        #expect(labels.contains { $0.hasPrefix("The Dock keeps a chat or a terminal beside every workspace.") })
        #expect(!labels.contains { $0.contains("dock.json") }, "no config wording on the page")
        #expect(labels.contains("⌥⌘B hides the Dock"), "the page says how to hide the dock: Cmd-W never does")
        page.hideShortcut = nil
        #expect(!Self.all(NSTextField.self, in: page).filter { !$0.isHidden }.map(\.stringValue).contains { $0.contains("hides") })
    }

    /// Open Chief (Austin 2026-12-15): with a Chief set up, a third choice opens it in the dock as an ordinary tab;
    /// without one the page keeps its two choices.
    @Test func theEmptyDockPageOffersOpenChiefOnlyWithAChief() throws {
        var picks: [DockEmptyView.Choice] = []
        let page = DockEmptyView { picks.append($0) }
        page.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        page.layoutSubtreeIfNeeded()
        func shown() -> [NSButton] { Self.all(NSButton.self, in: page).filter { !$0.isHiddenOrHasHiddenAncestor } }
        #expect(shown().map(\.title) == ["New Chat", "New Terminal"], "no Chief: two choices")

        page.opensChief = true
        page.layoutSubtreeIfNeeded()
        #expect(shown().map(\.title) == ["New Chat", "New Terminal", "Open Chief"])
        try #require(shown().last).performClick(nil)
        #expect(picks == [.chief])
        page.opensChief = false
        #expect(shown().map(\.title) == ["New Chat", "New Terminal"])
    }

    private static func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { child in ((child as? T).map { [$0] } ?? []) + all(type, in: child) }
    }
}
