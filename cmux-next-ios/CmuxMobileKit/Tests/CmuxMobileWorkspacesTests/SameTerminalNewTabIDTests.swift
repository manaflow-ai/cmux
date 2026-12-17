import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileWorkspaces

#if os(iOS)
import CmuxMobileAgentChat

/// Pair runs, 2026-12-14: after the first `kill -9` of the Mac's terminal daemon the terminal on
/// screen was listed under another tab id (surface 7, then 6428). The screen read one tab closed
/// and another opened: the terminal hid and its keyboard was gone. The Mac names the terminal a
/// tab shows (`WorkspaceTab.terminalID`), so the tab on screen stays the tab on screen.
@MainActor @Suite(.serialized) struct SameTerminalNewTabIDTests {
    static let mac = "mac-studio"
    static let terminalID = "term_769c"

    @MainActor final class Terminal: TerminalTabContent {
        var moved: [String] = []
        func page(for tab: WorkspaceTab, in workspace: Workspace, context: TerminalTabContext) -> AnyView { AnyView(EmptyView()) }
        func card(for tab: WorkspaceTab, in workspace: Workspace) -> AnyView { AnyView(EmptyView()) }
        func sameTerminal(from oldID: String, to tab: WorkspaceTab, in workspace: Workspace) { moved.append("\(oldID)>\(tab.id)") }
    }

    struct Rig {
        let store: AppStore
        let source: WorkspaceTabsSource
        let terminal: Terminal
        let clock: GridTestClock
    }

    /// The Mac's list with the workspace's terminal tab under `id` (nil: left out), showing
    /// `terminal`, and `extra` tabs after it.
    static func publish(_ store: AppStore, zsh id: String?, terminal: String? = terminalID, extra: [WorkspaceTab] = []) {
        let full = AppStore.mock(tabMemory: .inMemory([:])).workspaces.filter { $0.macID == mac }
        store.replaceWorkspaces(macID: mac, with: full.map { workspace -> Workspace in
            var workspace = workspace
            guard let index = workspace.tabs.firstIndex(where: { $0.id == "t-zsh" }) else { return workspace }
            let was = workspace.tabs.remove(at: index)
            if let id {
                var tab = WorkspaceTab(id: id, kind: .terminal, title: was.title, subtitle: was.subtitle)
                tab.terminalID = terminal
                workspace.tabs.insert(tab, at: index)
            }
            workspace.tabs.append(contentsOf: extra)
            return workspace
        })
    }

    static func rig(terminal id: String? = terminalID) -> Rig {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        store.macConnection[mac] = .connected
        publish(store, zsh: "t-zsh", terminal: id)
        let clock = GridTestClock()
        let terminal = Terminal()
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", terminal: terminal,
                                         sessions: AgentSessionDirectory(), clock: clock)
        source.opened()
        source.activate("t-zsh")
        source.refreshTabs()
        return Rig(store: store, source: source, terminal: terminal, clock: clock)
    }

    static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func theTerminalOnScreenStaysOnScreenUnderItsNewTabID() async throws {
        let rig = Self.rig()
        #expect(rig.source.activeTabID == "t-zsh")
        let viewID = try #require(rig.source.tabs.first { $0.id == "t-zsh" }).viewID

        // The Mac's daemon restarted: the same terminal, another surface.
        Self.publish(rig.store, zsh: "s6428")
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "s6428", "the terminal on screen is no longer the active tab")
        #expect(rig.source.tabs.map(\.id) == ["t-claude", "s6428", "t-docs"])
        #expect(rig.source.tabs.first { $0.id == "s6428" }?.viewID == viewID, "the tab's views were built again")
        #expect(rig.terminal.moved == ["t-zsh>s6428"])

        // Nothing is left of the old id to let go later.
        await Self.settle()
        rig.clock.advance(by: .seconds(60))
        await Self.settle()
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "s6428")
        #expect(rig.source.tabs.map(\.id) == ["t-claude", "s6428", "t-docs"])
        #expect(rig.terminal.moved == ["t-zsh>s6428"])
    }

    /// The restart's first tree lists neither id (the tab is held), the next one the new id.
    @Test func aTerminalMissingFromOneTreeThenListedUnderItsNewIDIsStillTheTabOnScreen() async {
        let rig = Self.rig()
        Self.publish(rig.store, zsh: nil)
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "t-zsh")
        await Self.settle()
        rig.clock.advance(by: .seconds(3))
        await Self.settle()

        Self.publish(rig.store, zsh: "s6428")
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "s6428")
        #expect(rig.source.tabs.map(\.id) == ["t-claude", "s6428", "t-docs"])
        #expect(rig.terminal.moved == ["t-zsh>s6428"])
        // The hold's clock, started for the old id, lets nothing go.
        rig.clock.advance(by: WorkspaceTabsSource.selectionHoldGrace)
        await Self.settle()
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "s6428")
    }

    /// Another terminal opening while this one is missing is another tab.
    @Test func anotherTerminalNeverTakesTheTabsPlace() {
        let rig = Self.rig()
        var other = WorkspaceTab(id: "s9", kind: .terminal, title: "zsh")
        other.terminalID = "term_other"
        Self.publish(rig.store, zsh: nil, extra: [other])
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "t-zsh")
        #expect(rig.source.tabs.map(\.id).contains("t-zsh"))
        #expect(rig.terminal.moved.isEmpty)
    }

    /// A Mac that names no terminal for its tabs (an older one): as before, the tab is held.
    @Test func aTabWithNoTerminalNamedIsNotFollowed() {
        let rig = Self.rig(terminal: nil)
        Self.publish(rig.store, zsh: "s6428", terminal: nil)
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "t-zsh")
        #expect(rig.terminal.moved.isEmpty)
    }

    /// A terminal that was not the tab on screen moves too, and the selection stays where it was.
    @Test func aTerminalInTheBackgroundMovesAndTheSelectionStays() {
        let rig = Self.rig()
        rig.source.activate("t-claude")
        rig.source.refreshTabs()
        Self.publish(rig.store, zsh: "s6428")
        rig.source.refreshTabs()
        #expect(rig.source.activeTabID == "t-claude")
        #expect(rig.source.tabs.map(\.id) == ["t-claude", "s6428", "t-docs"])
        #expect(rig.terminal.moved == ["t-zsh>s6428"])
    }
}
#endif
