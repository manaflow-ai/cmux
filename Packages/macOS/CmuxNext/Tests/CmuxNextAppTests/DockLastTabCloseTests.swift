import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextDesignTokens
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

    // MARK: Dragging the dock's last tab away

    @Test func draggingTheDocksLastTabAwayKeepsTheDockWorkspace() {
        // Austin 2026-12-16: dragging Chief, the dock's only tab, out of the dock closed the dock's workspace, so the
        // dock vanished (or kept a dead workspace and ⌥⌘B stopped opening it) instead of showing the empty Dock page.
        var dock = TabDragContext(sourcePaneID: "pane-dock", sourcePaneTabCount: 1, sourceWorkspaceID: "ws-dock",
                                  sourceWorkspaceTabCount: 1, draggedTabCount: 1)
        #expect(dock.emptiesSourceWorkspace, "a sidebar workspace's last tab takes the workspace with it")
        dock.sourceWorkspaceStays = true
        #expect(!dock.emptiesSourceWorkspace, "the dock's workspace stays, emptied, on the empty Dock page")
        #expect(dock.emptiesSourcePane, "its pane still goes with the tab")
        let sidebar = TabDropProposal(kind: .newWorkspace(groupID: nil, index: 0), highlightFrame: .zero)
        #expect(TabDragResolver.outcome(for: sidebar, insideWindow: true, screenPoint: .zero, context: dock)
                == .newWorkspace(groupID: nil, index: 0), "into the sidebar: the tab makes a new workspace, the dock stays")
        #expect(TabDragResolver.outcome(for: nil, insideWindow: false, screenPoint: .zero, context: dock)
                == .tearOff(screenPoint: .zero), "out of the window: the tab tears off, the dock stays")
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
        let page = DockEmptyView { terminal in if terminal { terminals += 1 } else { chats += 1 } }
        page.frame = NSRect(x: 0, y: 0, width: 320, height: 600)
        page.hideShortcut = "⌥⌘B"
        page.layoutSubtreeIfNeeded()

        let buttons = Self.all(NSButton.self, in: page).filter { !$0.isHidden }
        #expect(buttons.map(\.title) == ["New Chat", "New Terminal"], "without a Chief source, only chat and terminal are available")
        #expect(buttons.allSatisfy { $0.keyEquivalent.isEmpty }, "no default button: nothing is drawn in the accent color")
        let chat = try #require(buttons.first), terminal = try #require(buttons.last)
        chat.performClick(nil)
        terminal.performClick(nil)
        #expect((chats, terminals) == (1, 1))
        var opened: [String] = []
        page.configureChief(title: "Chief", conversation: { "conv_chief" }, open: { opened.append($0) })
        let chief = try #require(Self.all(NSButton.self, in: page).first { $0.title == "Chief" })
        // Austin 2026-12-16: New Chat and New Terminal in one row, Chief centered under them, all one width.
        for width: CGFloat in [220, 360, 520, 900] {
            page.frame.size.width = width
            page.layoutSubtreeIfNeeded()
            let chatFrame = page.convert(chat.bounds, from: chat), terminalFrame = page.convert(terminal.bounds, from: terminal)
            let chiefFrame = page.convert(chief.bounds, from: chief)
            #expect(!chief.isHidden && chief.bounds.width > 0 && chief.bounds.width <= width)
            #expect(chat.bounds.width == terminal.bounds.width && terminal.bounds.width == chief.bounds.width, "width \(width)")
            #expect(abs(chiefFrame.midX - page.bounds.midX) <= 1, "Chief is centered (width \(width))")
            #expect(!chiefFrame.intersects(terminalFrame) && !chiefFrame.intersects(chatFrame))
            if width >= 360 {
                #expect(chatFrame.midY == terminalFrame.midY && chatFrame.maxX < terminalFrame.minX, "one row at width \(width)")
                #expect(abs((chatFrame.minX + terminalFrame.maxX) / 2 - page.bounds.midX) <= 1, "the row is centered (width \(width))")
            } else {
                #expect(chatFrame.minX == chiefFrame.minX && terminalFrame.minX == chiefFrame.minX, "a narrow dock stacks all three")
            }
        }
        chief.performClick(nil)
        #expect(opened == ["conv_chief"] && chats == 1 && terminals == 1)
        page.configureChief(title: nil, conversation: { nil }, open: { _ in })
        #expect(chief.isHidden)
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

    private static func all<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        view.subviews.flatMap { child in ((child as? T).map { [$0] } ?? []) + all(type, in: child) }
    }
}
