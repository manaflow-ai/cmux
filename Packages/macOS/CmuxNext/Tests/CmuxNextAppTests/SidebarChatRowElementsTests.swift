import AppKit
@testable import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Settings > Sidebar > Workspaces: "for the workspaces none of these actually work". Folder, Git branch and Agent
/// status read a terminal's shell or an agent's hooks, and an agent chat workspace has neither, so turning them on
/// changed no chat row. A chat's row now reads its session's folder, that folder's branch (acpmux `cwd`, `gitBranch`)
/// and its turn state, on this Mac and for a Cloud chat; each toggle shows or hides that on the rendered row.
@MainActor @Suite(.serialized)
struct SidebarChatRowElementsTests {
    static let host = "install:sidebar-chat-row-elements"
    static let session = "0192f4c0-7e36-7a12-9d21-2c58f40a7001"
    static let folder = NSHomeDirectory() + "/fun/cmux"
    static let branch = "feat-row-toggles"

    /// One workspace holding only an agent chat of ``session`` on ``host`` (a mirrored acpmux's, so its facts are read).
    private func chatWorkspace() throws -> WorkspaceModel {
        var chat = TabSnapshot(surface: 1, kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: Self.session, harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [chat])])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "Fix the sidebar", screens: [screen])]))
        return try #require(store.workspaces.first)
    }

    /// The chat's session as acpmux reports it: in ``folder`` on ``branch``, in state `state`.
    private func report(_ state: AgentTurnState?) {
        var detail = AgentChatDetail(cwd: Self.folder)
        detail.branch = Self.branch
        AgentTurnStateStore.shared.apply(session: Self.session, state: state, lastMessage: nil, muted: false, title: "Fix the sidebar",
                                         detail: detail, recordsTimeline: false)
    }

    /// The chat workspace's row as mapped, with the turn store holding its session in `state`.
    private func mappedRow(_ state: AgentTurnState? = .working) throws -> SidebarWorkspace {
        AgentTurnStateStore.shared.mirroredHosts.insert(Self.host)
        report(state)
        return SidebarMapping.shared.row(try chatWorkspace(), machine: .local)
    }

    private func cleanUp() {
        AgentTurnStateStore.shared.sessionEnded(Self.session)
        AgentTurnStateStore.shared.mirroredHosts.remove(Self.host)
    }

    /// What the row draws with exactly `shown` on (`sidebar.workspaceRow.*`).
    private func rendered(_ row: SidebarWorkspace, _ shown: Set<WorkspaceRowElement>) -> WorkspaceRowContent {
        var options = SidebarLayoutOptions()
        options.workspaceRow = WorkspaceRowPreferences(base: WorkspaceRowElements(shown: shown))
        return options.rowContent(row, machine: nil)
    }

    @Test func aChatRowCarriesItsSessionsFolderBranchAndState() throws {
        defer { cleanUp() }
        let row = try mappedRow(.working)
        #expect(row.directory == "~/fun/cmux", "the chat's folder did not reach its row")
        #expect(row.branch == Self.branch, "the chat's branch did not reach its row")
        #expect(row.status == nil, "a chat's state is not a hook's status line (an expanded row's line reads that)")
        #expect(row.chatStatus == SidebarStatusSection.working.title)
    }

    @Test func folderTogglesTheChatRowsFolder() throws {
        defer { cleanUp() }
        let row = try mappedRow()
        #expect(rendered(row, []).detail == nil, "the default row grew a second line")
        #expect(rendered(row, [.directory]).detail == "~/fun/cmux")
    }

    @Test func gitBranchTogglesTheChatRowsBranch() throws {
        defer { cleanUp() }
        let row = try mappedRow()
        #expect(rendered(row, []).detail == nil)
        #expect(rendered(row, [.branch]).detail == Self.branch)
        #expect(rendered(row, [.directory, .branch]).detail == "~/fun/cmux" + WorkspaceRowContent.separator + Self.branch)
    }

    @Test func agentStatusTogglesWhetherTheChatWorksWaitsOrIdles() throws {
        defer { cleanUp() }
        #expect(rendered(try mappedRow(.working), []).trailingStatus == nil, "the default row says a status")
        for (state, word) in [(AgentTurnState.working, SidebarStatusSection.working.title),
                              (.needsInput, SidebarStatusSection.needsYou.title),
                              (.failed, SidebarStatusSection.failed.title),
                              (.done, SidebarStatusSection.idle.title),
                              (nil, SidebarStatusSection.idle.title)] as [(AgentTurnState?, String)] {
            let shown = rendered(try mappedRow(state), [.agentStatus])
            #expect(shown.trailingStatus == word, "\(String(describing: state)) read \(String(describing: shown.trailingStatus))")
        }
    }

    /// A New Tab page is no chat yet: a workspace showing only one says no folder, branch or status (seen live: an empty
    /// workspace's row said "Idle" with Agent status on).
    @Test func aNewTabPageNamesNoFolderBranchOrStatus() throws {
        defer { cleanUp() }
        AgentTurnStateStore.shared.mirroredHosts.insert(Self.host)
        report(nil)
        let workspace = try chatWorkspace()
        let page = try #require(workspace.allTabs.first { $0.agentSession != nil })
        let row = SidebarMapping.shared.row(workspace, machine: .local, newTabPages: [page.id])
        #expect(row.chatStatus == nil && row.directory == nil && row.branch == nil)
        #expect(rendered(row, [.agentStatus, .directory, .branch]).trailingStatus == nil)
        #expect(SidebarMapping.shared.row(workspace, machine: .local).chatStatus == SidebarStatusSection.idle.title,
                "the same tab as a chat says its state")
    }

    @Test func aShellsOwnFolderAndBranchStillWin() throws {
        defer { cleanUp() }
        AgentTurnStateStore.shared.mirroredHosts.insert(Self.host)
        report(.working)
        var shell = TabSnapshot(surface: 2, kind: .pty, cwd: "/tmp/project")
        shell.title = "npm test"
        var chat = TabSnapshot(surface: 1, kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: Self.session, harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [shell, chat])])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let row = SidebarMapping.shared.row(try #require(store.workspaces.first), machine: .local)
        #expect(row.directory == "/tmp/project")
        #expect(row.branch == nil, "the shell's folder reports no branch; the chat's folder's branch is another folder's")
    }

    /// An idle shell at this Mac's home beside the chat names no folder of its own (the face rules leave the row to the
    /// chat): the row says the chat's folder, and that folder's branch.
    @Test func anIdleShellAtHomeLeavesTheFolderToTheChat() throws {
        defer { cleanUp() }
        AgentTurnStateStore.shared.mirroredHosts.insert(Self.host)
        report(.working)
        var shell = TabSnapshot(surface: 2, kind: .pty, cwd: NSHomeDirectory())
        shell.title = "zsh"
        var chat = TabSnapshot(surface: 1, kind: .conversation, cwd: nil)
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: Self.host, session: Self.session, harness: "claude"))
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [PaneSnapshot(id: 1, tabs: [shell, chat])])
        let store = DaemonStore()
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "w", screens: [screen])]))
        let row = SidebarMapping.shared.row(try #require(store.workspaces.first), machine: .local)
        #expect(row.directory == "~/fun/cmux")
        #expect(row.branch == Self.branch)
    }

    @Test func theChatsFolderIsShortenedAsAShellPromptWritesIt() {
        let mapping = SidebarMapping.shared
        #expect(SidebarChatRowFacts.directory("/tmp/own", chat: nil, local: true, mapping: mapping) == "/tmp/own", "the face's folder wins")
        #expect(SidebarChatRowFacts.directory(nil, chat: nil, local: true, mapping: mapping) == nil)
        let turns = AgentTurnStateStore.shared
        turns.mirroredHosts.insert(Self.host)
        defer { cleanUp() }
        let ref = AgentSessionRef(host: Self.host, session: Self.session, harness: "claude")
        for (folder, local, shown) in [(NSHomeDirectory() + "/fun/cmux", true, "~/fun/cmux"), ("/tmp/project", true, "/tmp/project"),
                                       ("/home/cmux/app", false, "~/app"), ("", true, nil)] as [(String, Bool, String?)] {
            turns.apply(session: Self.session, state: nil, lastMessage: nil, muted: false, title: nil,
                        detail: AgentChatDetail(cwd: folder.isEmpty ? nil : folder), recordsTimeline: false)
            #expect(SidebarChatRowFacts.directory(nil, chat: ref, local: local, mapping: mapping) == shown, "\(folder)")
        }
    }

    /// A Cloud chat: this Mac's watch never lists it; its page notes its summary, which now keeps its folder and branch.
    @Test func aCloudChatsFolderAndBranchAreNotedFromItsPage() {
        let turns = AgentTurnStateStore()
        turns.localHost = "install:this-mac"
        let cloud = "install:cloud-vm-row-elements"
        turns.noteRemote(["sessionId": "s-cloud", "cwd": "/home/cmux/app", "gitBranch": "main", "indicator": "working",
                          AgentTurnStateStore.wireKey: "w1"], host: cloud, machine: "vm-1")
        let ref = AgentSessionRef(host: cloud, session: "s-cloud", harness: "claude")
        #expect(turns.folder(for: ref) == "/home/cmux/app")
        #expect(turns.branch(for: ref) == "main")
        #expect(turns.state(for: ref) == .working)
        #expect(SidebarChatRowFacts.status(turns.state(for: ref)) == .working)
    }

    @Test func aSummarysBranchIsRead() {
        let detail = AgentChatDetail.of(summary: ["cwd": "/tmp/x", "gitBranch": " feature "])
        #expect(detail?.cwd == "/tmp/x")
        #expect(detail?.branch == "feature")
        #expect(AgentChatDetail.of(summary: ["cwd": "/tmp/x"])?.branch == nil)
    }
}
