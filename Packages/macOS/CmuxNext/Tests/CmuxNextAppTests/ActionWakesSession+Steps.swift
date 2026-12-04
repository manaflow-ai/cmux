import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextSidebar
import Foundation
import Testing

/// One measured step of ``ActionWakesSession/runSteps()``: an action's key turn (its real entry point: the store's
/// intent that the key's handler makes, or the pane, focus or sidebar call that the click or key makes), or the
/// daemon's echo of it (the events the daemon sends back, applied as `DaemonStore.drain` applies them).
enum ActionWakesStep: String, CaseIterable, Sendable {
    case titleChange = "title change of one terminal tab"
    case agentDone = "agent chat working to done"
    case selectTab = "select another tab in the pane"
    case focusPane = "focus another pane"
    case zoom = "zoom a pane"
    case unzoom = "unzoom a pane"
    case newTerminalTab = "new terminal tab (key)"
    case newTerminalTabEcho = "new terminal tab (daemon echo)"
    case newBrowserTab = "new browser tab (key)"
    case newBrowserTabEcho = "new browser tab (daemon echo)"
    case closeTab = "close a tab that is not the last of its pane (key)"
    case closeTabEcho = "close a tab that is not the last of its pane (daemon echo)"
    case splitRight = "split right (key)"
    case splitDown = "split down (key)"
    case newColumn = "new column (key)"
    case closeLastTab = "close the last tab of a pane (key)"
    case closeLastTabEcho = "close the last tab of a pane: the pane goes (daemon echo)"
    case closePane = "close a pane of two tabs (daemon echo)"
    case newWorkspace = "new workspace (key)"
    case switchWorkspace = "switch to another workspace"
    case switchBack = "switch back to the workspace"

    /// The workspaces whose cache entries the step may build again: the one acted on (both for a switch).
    var actedWorkspaces: Int { self == .switchWorkspace || self == .switchBack ? 2 : 1 }
}

extension ActionWakesSession {
    /// Every step, in order, on the acted workspace (the switch steps last): the same sequence in every session, so
    /// the state each step acts on is the same whatever the rest of the session holds.
    func runSteps() async throws -> [ActionWakesStep: ActionWakesCount] {
        typealias Session = ActionWakesSession
        let s = { Session.surface(1, $0) }
        var counts: [ActionWakesStep: ActionWakesCount] = [:]
        let store = store

        counts[.titleChange] = try await measure { apply([.titleChanged(surface: s(1), title: "vim", activity: nil)]) }

        let turns = AgentTurnStateStore.shared
        turns.apply(session: Session.actedSession, state: .working, lastMessage: nil, muted: false, title: nil, detail: nil)
        counts[.agentDone] = try await measure {
            turns.apply(session: Session.actedSession, state: .done, lastMessage: nil, muted: false, title: nil, detail: nil)
        }

        let second = try tab(s(2)).id
        counts[.selectTab] = try await measure { try pane(Session.p1).select(StripTabID(second)) }
        let other = try #require(content.panes.first { $0.value.pane.handle == Session.p2 }?.key, "fixture: no pane 12 shown")
        counts[.focusPane] = try await measure { try PaneHandlers.focus(other, in: content) }

        let (zoom, unzoom) = (ClientTransactionID.generate(), ClientTransactionID.generate())
        counts[.zoom] = try await measure { store.intend(.zoomPane(pane: Session.p1, zoomed: true), transaction: zoom) }
        counts[.unzoom] = try await measure { store.intend(.zoomPane(pane: Session.p1, zoomed: false), transaction: unzoom) }
        store.rejectIntent(zoom)
        store.rejectIntent(unzoom)

        try await newTab(.newTerminalTab, into: &counts)
        try await newTab(.newBrowserTab, into: &counts)

        // Cmd-W on the tab the select step showed: the pane's local half of every tab close (`prepareClose`, what
        // `PaneController.close` runs before it sends), then the daemon's `tab-closed` and the reply's settle.
        let closed = try tab(s(2)).id
        counts[.closeTab] = try await measure { _ = try pane(Session.p1).prepareClose([StripTabID(closed)]) }
        let close = try closeTransaction(s(2))
        counts[.closeTabEcho] = try await measure {
            apply([.tabClosed(tabDelta(Session.p1, s(2), Self.terminalEntity(s(2)), transaction: close))])
            store.noteSettled(close, at: sequence)
        }

        // The stand-ins of Cmd-D, Cmd-Shift-D and New Column; each goes again (as a refused create does) before the next.
        for (step, provisional, direction) in [(ActionWakesStep.splitRight, ProvisionalPane(), SplitDirection.right),
                                               (.splitDown, ProvisionalPane(), .down), (.newColumn, ProvisionalPane(columnWidth: 0.5), .right)] {
            let transaction = ClientTransactionID.generate()
            counts[step] = try await measure {
                store.intend(.splitPane(pane: Session.p1, direction: direction, ratio: 0.5, provisional: provisional), transaction: transaction)
            }
            store.rejectIntent(transaction)
        }

        // Pane 13's only tab closes: the tab leaves in the key's turn; the daemon closes the pane and lays the screen out.
        let only = try tab(s(7)).id
        counts[.closeLastTab] = try await measure { _ = try pane(Session.p3).prepareClose([StripTabID(only)]) }
        let last = try closeTransaction(s(7))
        counts[.closeLastTabEcho] = try await measure {
            apply([.tabClosed(tabDelta(Session.p3, s(7), Self.terminalEntity(s(7)), transaction: last)),
                   .paneClosed(paneDelta(Session.p3)),
                   .layoutChanged(screen: Session.screen, layout: ScreenLayoutDelta(layout: .split(
                       id: nil, resourceID: nil, direction: .right, ratio: 0.5, a: .leaf(Session.p1), b: .leaf(Session.p2))), transaction: nil)])
            store.noteSettled(last, at: sequence)
        }
        // Close Pane on pane 12 (two tabs): the daemon's events (with a connection the key's turn changes no record).
        counts[.closePane] = try await measure {
            apply([.tabClosed(tabDelta(Session.p2, s(5), Self.terminalEntity(s(5)))), .tabClosed(tabDelta(Session.p2, s(6), Self.terminalEntity(s(6)))),
                   .paneClosed(paneDelta(Session.p2)),
                   .layoutChanged(screen: Session.screen, layout: ScreenLayoutDelta(layout: .leaf(Session.p1)), transaction: nil)])
        }

        // Cmd-N's stand-in workspace; it goes again (as a refused create does) before the switch steps.
        let made = ClientTransactionID.generate()
        let first = ProvisionalTab().terminal(TerminalID.generate(), cwd: nil)
        counts[.newWorkspace] = try await measure {
            store.intend(.createWorkspace(provisional: ProvisionalWorkspace(key: WorkspaceKey.generate(), name: "new", tab: first), index: nil),
                         transaction: made)
        }
        store.rejectIntent(made)

        // A sidebar click on another workspace, then on the acted one again.
        counts[.switchWorkspace] = try await measure {
            SidebarNavigation.activate(.workspace(CmuxNextSidebar.WorkspaceID(Session.key(2))), in: controller, services)
        }
        try #require(controller.state.workspaceID == Session.key(2), "fixture: the switch showed \(controller.state.workspaceID ?? "nothing")")
        counts[.switchBack] = try await measure {
            SidebarNavigation.activate(.workspace(CmuxNextSidebar.WorkspaceID(Session.actedKey)), in: controller, services)
        }
        return counts
    }

    /// New Terminal Tab or New Browser Tab on pane 11: the stand-in in the key's turn, then the daemon's `tab-added`
    /// carrying the create's transaction, the reply's surface and its settle.
    private func newTab(_ step: ActionWakesStep, into counts: inout [ActionWakesStep: ActionWakesCount]) async throws {
        let provisional = ProvisionalTab(), transaction = ClientTransactionID.generate(), terminal = TerminalID.generate()
        let browser = step == .newBrowserTab
        let url = "http://127.0.0.1:9/new"
        let standIn = browser ? provisional.browser(url: url, engine: "cef", profile: nil) : provisional.terminal(terminal, cwd: nil)
        counts[step] = try await measure {
            store.intend(.createTab(pane: Self.p1, provisional: standIn), transaction: transaction)
        }
        let made = SurfaceID(rawValue: browser ? 900_002 : 900_001)
        let entity = browser
            ? TabSnapshot(surface: made, kind: .browser, url: url, browserRenderer: "frontend", browserEngine: "cef")
            : TabSnapshot(surface: made, terminalID: terminal, kind: .pty)
        let index = try pane(Self.p1).pane.tabs.firstIndex { $0.surface == provisional.surface }
        counts[browser ? .newBrowserTabEcho : .newTerminalTabEcho] = try await measure {
            apply([.tabAdded(tabDelta(Self.p1, made, entity, index: index, transaction: transaction))])
            ProvisionalTab.created(transaction, surface: made, in: store)
            store.noteSettled(transaction, at: sequence)
        }
        try #require(store.tab(surface: made) != nil, "fixture: the daemon's \(step.rawValue) is not listed")
    }

    /// The transaction of the pending close of `surface` (the close intent `prepareClose` made).
    private func closeTransaction(_ surface: SurfaceID) throws -> ClientTransactionID {
        try #require(store.intentLog.entries.last { if case .closeTabs(let surfaces) = $0.kind { surfaces.contains(surface) } else { false } }?.transaction,
                     "fixture: no close intent for tab \(surface.rawValue)")
    }

    private static func terminalEntity(_ surface: SurfaceID) -> TabSnapshot { TabSnapshot(surface: surface, title: "zsh") }

    private func tabDelta(_ pane: PaneID, _ surface: SurfaceID, _ entity: TabSnapshot, index: Int? = nil,
                          transaction: ClientTransactionID? = nil) -> TabDelta {
        TabDelta(workspace: Self.handle, screen: Self.screen, pane: pane, surface: surface, index: index, entity: entity,
                 clientTransactionID: transaction)
    }

    private func paneDelta(_ pane: PaneID) -> PaneDelta {
        PaneDelta(workspace: Self.handle, screen: Self.screen, pane: pane, index: nil, entity: PaneSnapshot(id: pane, tabs: []),
                  clientTransactionID: nil)
    }
}
