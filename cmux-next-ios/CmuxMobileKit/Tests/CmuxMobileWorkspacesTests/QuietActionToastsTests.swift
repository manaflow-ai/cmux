#if os(iOS)
import CmuxMobileBrowserStream
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// Redundant-UI audit (workspaces-20, workspaces-21, chat-21; Aziz's rule "no banners, toasts or
/// cards for minor things"): an action the person just did shows no toast that repeats it. The
/// result is already on screen (the tab leaves the strip, the group's tabs arrive, the layout
/// changes back, the mute row's title flips), and the Mac says nothing for any of them. These fail
/// if a success or info toast comes back on one of these paths. A refusal still has its toast
/// (`aRefusedMoveStillSaysSo`).
@MainActor @Suite(.serialized) struct QuietActionToastsTests {
    func make(_ backend: MockWorkspaceCreationBackend = MockWorkspaceCreationBackend(latency: .zero))
        -> (AppStore, WorkspaceTabsSource, MockWorkspaceCreationBackend) {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: WorkspaceCreator(store: store, backend: backend))
        return (store, source, backend)
    }

    @Test func moveTabToAnotherWorkspaceIsQuiet() async {
        let (store, source, _) = make()
        let before = store.workspace(id: "ws-web")?.tabs.count ?? 0
        await source.move("t-zsh", to: "ws-web")
        #expect(!source.tabs.contains { $0.id == "t-zsh" }, "the tab left the strip")
        #expect(store.workspace(id: "ws-web")?.tabs.count == before + 1)
        #expect(source.toastText == nil)
    }

    @Test func moveTabToANewWorkspaceIsQuiet() async {
        let (_, source, _) = make()
        await source.move("t-zsh", to: nil)
        #expect(!source.tabs.contains { $0.id == "t-zsh" })
        #expect(source.toastText == nil)
    }

    @Test func aRefusedMoveStillSaysSo() async {
        let (_, source, backend) = make()
        backend.failNext = "unknown surface"
        await source.move("t-docs", to: "ws-web")
        #expect(source.tabs.contains { $0.id == "t-docs" })
        #expect(source.toastText == "Couldn't move Swift docs.", "a failure is not a success echo: it keeps its line")
    }

    @Test func movingATabGroupAwayIsQuiet() async {
        let (store, source, _) = make()
        for id in ["t-zsh", "t-docs"] {
            store.updateTab(id, in: "ws-cmux") { $0.group = WorkspaceTab.TabGroupRef(id: "tgrp_q", name: "Jobs", color: "red") }
        }
        source.route = .tabGroup("tgrp_q")
        await source.editGroup(.moveToNewWorkspace, group: "tgrp_q")
        #expect(source.route == nil, "the group's page closes")
        #expect(source.toastText == nil)

        source.route = .tabGroup("tgrp_q")
        await source.editGroup(.moveToWorkspace("ws-web"), group: "tgrp_q")
        #expect(source.route == nil)
        #expect(source.toastText == nil)
    }

    @Test func reopeningAndDeletingASavedGroupAreQuiet() async throws {
        let (_, source, backend) = make()
        let release = SavedTabGroup(id: "saved_q", name: "Release", color: "orange", terminals: 2)
        backend.savedGroups = [release]
        await source.reopenSaved(release, besides: "t-zsh")
        #expect(backend.reopenedGroups.map(\.saved) == ["saved_q"])
        #expect(source.toastText == nil)
        await source.deleteSaved(release)
        #expect(backend.savedGroups.isEmpty)
        #expect(source.toastText == nil)
    }

    @Test func aBackgroundLinkTabIsQuiet() async throws {
        let (_, source, _) = make()
        let count = source.tabs.count
        let behind = RemoteBrowserOpenTab(request: 1, url: "https://example.com/b", disposition: .backgroundTab, userGesture: true)
        let id = try #require(await source.openLinkTab(behind, from: "t-docs"))
        #expect(source.tabs.count == count + 1 && source.tabs.contains { $0.id == id }, "its chip is in the strip")
        #expect(source.toastText == nil)
    }

    /// Mute / Unmute Chat Notifications toggles silently; the row's title flips (as the Mac's does).
    @Test func muteChatNotificationsIsQuietAndTheTitleFlips() throws {
        let (_, source, _) = make()
        let chat = try #require(source.workspaceTab("t-claude"))
        let mac = try #require(source.workspace?.macID)
        ChatMuteList.shared.setMuted(false, mac: mac, session: "session-t-claude")
        defer { ChatMuteList.shared.setMuted(false, mac: mac, session: "session-t-claude") }

        let mute = try #require(source.muteItems(chat).first)
        #expect(mute.title == "Mute Chat Notifications")
        mute.action()
        #expect(ChatMuteList.shared.isMuted(mac: mac, session: "session-t-claude"))
        #expect(source.toastText == nil)

        let unmute = try #require(source.muteItems(chat).first)
        #expect(unmute.title == "Unmute Chat Notifications")
        unmute.action()
        #expect(!ChatMuteList.shared.isMuted(mac: mac, session: "session-t-claude"))
        #expect(source.toastText == nil)
    }

    /// Equalize Splits with nothing to equalize, Undo Layout Change, Move Pane to New Workspace and
    /// Fork Conversation into a new workspace: no toast.
    @Test func paneActionsAreQuiet() async throws {
        let store = AppStore.mock(tabMemory: .inMemory([:]))
        let backend = QuietPaneBackend(store: store)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: WorkspaceCreator(store: store, backend: backend))
        await source.equalizeSplits()
        #expect(backend.equalized == 1)
        #expect(source.toastText == nil, "a no-op Equalize does nothing, as on the Mac")
        await source.undoLayout()
        #expect(backend.undone == 1)
        #expect(source.toastText == nil)
        await source.movePaneToNewWorkspace(WorkspaceLayout.Pane(id: 1, tabIDs: ["t-zsh"]))
        #expect(backend.movedPanes == [1])
        #expect(source.toastText == nil)
        await source.fork("t-claude", to: .workspace)
        #expect(store.workspaces.contains { $0.id == "ws-forked" })
        #expect(source.toastText == nil)
    }
}

/// Every pane action succeeds; Equalize has nothing to change (0), and a fork lands in "Forked Here".
@MainActor final class QuietPaneBackend: WorkspaceCreationBackend, WorkspacePaneBackend {
    let store: AppStore
    private(set) var equalized = 0
    private(set) var undone = 0
    private(set) var movedPanes: [Int] = []
    init(store: AppStore) { self.store = store }
    func canCreate(on macID: String) -> Bool { true }
    func options(on macID: String) -> WorkspaceCreationOptions { .basic }
    func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
    func canEditTabs(on macID: String) -> Bool { true }
    func canEditPanes(on macID: String) -> Bool { true }
    func split(_ pane: Int, _ direction: PaneSplit, in workspace: Workspace) async throws -> WorkspaceTab { throw CancellationError() }
    func newPane(from pane: Int, column: Bool, in workspace: Workspace) async throws -> WorkspaceTab { throw CancellationError() }
    func toggleZoom(_ pane: Int, in workspace: Workspace) async throws {}
    func swap(_ pane: Int, _ direction: PaneSwap, in workspace: Workspace) async throws {}
    func renamePane(_ pane: Int, to name: String, in workspace: Workspace) async throws {}
    func closePane(_ pane: Int, in workspace: Workspace) async throws {}
    func equalizeSplits(in workspace: Workspace) async throws -> Int { equalized += 1; return 0 }
    func undoLayout(in workspace: Workspace, confirming confirmation: LayoutUndoConfirmation?) async throws -> LayoutUndoOutcome {
        undone += 1
        return .undone
    }
    func moveTab(_ tab: WorkspaceTab, toNewSplit edge: TabSplitEdge, in workspace: Workspace) async throws {}
    func moveTabToNewColumn(_ tab: WorkspaceTab, in workspace: Workspace) async throws {}
    func moveTab(_ tab: WorkspaceTab, toPane pane: Int, in workspace: Workspace) async throws {}
    func movePaneToNewWorkspace(_ pane: Int, in workspace: Workspace) async throws -> Workspace {
        movedPanes.append(pane)
        return Workspace(id: "ws-moved", macID: workspace.macID, title: "Moved Pane", directory: "~", tabs: [], lastActivityAt: Date())
    }
    func forkAgentChat(_ tab: WorkspaceTab, to destination: ChatForkDestination, in workspace: Workspace) async throws -> WorkspaceTab {
        let copy = WorkspaceTab(id: "s-fork", kind: .agent, title: tab.title, subtitle: "", harness: "claude")
        store.workspaces.append(Workspace(id: "ws-forked", macID: workspace.macID, title: "Forked Here", directory: "~",
                                          tabs: [copy], lastActivityAt: Date()))
        return copy
    }
}
#endif
