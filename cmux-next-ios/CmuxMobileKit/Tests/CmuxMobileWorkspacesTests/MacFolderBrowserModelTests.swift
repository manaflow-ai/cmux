import CmuxMobileModel
import Foundation
import Testing
#if os(iOS)
@testable import CmuxMobileWorkspaces

/// The folder browser reads one folder a page at a time from the Mac, keeps the folders read lately
/// (shown at once on the way back), drops them on a memory warning, and lists hidden entries only
/// when asked. Every chat on the Mac is searched by the Mac when it can.
@MainActor
struct MacFolderBrowserModelTests {
    final class Folders: MacFolderBrowsing {
        var reads: [(path: String?, hidden: Bool, cursor: String?)] = []
        var refuse = false
        func canBrowseFolders(on macID: String) -> Bool { true }
        func folderPage(_ path: String?, hidden: Bool, cursor: String?, on macID: String) async throws -> MacFolderPage {
            reads.append((path, hidden, cursor))
            if refuse { throw WorkspaceCreationError("refused", isForPerson: true) }
            let folder = path ?? "/Users/me"
            let names = (hidden ? [".git"] : []) + (0..<250).map { String(format: "p%03d", $0) }
            let start = cursor.flatMap(Int.init) ?? 0
            let end = min(names.count, start + 100)
            return MacFolderPage(path: folder, parent: folder == "/" ? nil : "/Users", home: "/Users/me",
                                 entries: names[start..<end].map {
                                     MacFolderEntry(path: folder + "/" + $0, name: $0, kind: .folder, hidden: $0.hasPrefix("."))
                                 },
                                 nextCursor: end < names.count ? String(end) : nil, total: names.count)
        }
        func agentCatalog(on macID: String) async throws -> AgentCatalog { .empty }
        func startChat(inFolder folder: String, start: AgentChatStart, on macID: String) async throws -> Workspace {
            throw WorkspaceCreationError("no", isForPerson: true)
        }
    }

    @Test func opensHomeThenPagesTheFolder() async {
        let folders = Folders()
        let model = MacFolderBrowserModel(macID: "m", backend: folders)
        await model.open(nil)
        #expect(model.phase == .loaded)
        #expect(model.path == "/Users/me")
        #expect(model.rows.count == 100)
        #expect(model.edge == .more)
        await model.loadMore()
        await model.loadMore()
        #expect(model.rows.count == 250)
        #expect(model.edge == .end)
        #expect(folders.reads.map(\.cursor) == [nil, "100", "200"])
        // Never a recursive walk: only the folder on screen is read.
        #expect(Set(folders.reads.map { $0.path ?? "home" }).count <= 2)
    }

    @Test func aFolderReadLatelyShowsAtOnceOnTheWayBack() async {
        let folders = Folders()
        let model = MacFolderBrowserModel(macID: "m", backend: folders)
        await model.open("/Users/me")
        await model.loadMore()
        await model.open("/")
        #expect(model.path == "/")
        await model.open("/Users/me")
        // Its later page stays: the first page read again is the same.
        #expect(model.rows.count == 200)
    }

    @Test func aMemoryWarningDropsTheCacheButNotTheFolderOnScreen() async {
        let folders = Folders()
        let model = MacFolderBrowserModel(macID: "m", backend: folders)
        await model.open("/a")
        await model.open("/b")
        #expect(model.cache.count == 2)
        model.purge()
        #expect(model.cache.count == 0)
        #expect(model.path == "/b")
        #expect(!model.rows.isEmpty)
    }

    @Test func hiddenEntriesAreAskedForNotFiltered() async {
        let folders = Folders()
        let model = MacFolderBrowserModel(macID: "m", backend: folders)
        await model.open("/Users/me")
        #expect(!model.rows.contains { $0.hidden })
        await model.setShowsHidden(true)
        #expect(folders.reads.last?.hidden == true)
        #expect(folders.reads.last?.path == "/Users/me")
        #expect(model.rows.first?.name == ".git")
    }

    @Test func aRefusalSaysWhy() async {
        let folders = Folders()
        folders.refuse = true
        let model = MacFolderBrowserModel(macID: "m", backend: folders)
        await model.open("/private")
        guard case .failed(let message) = model.phase else { Issue.record("a refusal showed no failure"); return }
        #expect(message.contains("refused"))
    }

    // MARK: Every chat on the Mac, searched by the Mac

    final class Chats: AgentChatsBackend {
        var searches: Bool
        var asked: [(cursor: String?, query: String)] = []
        init(searches: Bool) { self.searches = searches }
        func canListAgentChats(on macID: String) -> Bool { true }
        func searchesAgentChats(on macID: String) -> Bool { searches }
        func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
            try await agentChats(on: macID, cursor: cursor, query: "")
        }
        func agentChats(on macID: String, cursor: String?, query: String) async throws -> AgentChatPage {
            asked.append((cursor, query))
            let chat = AgentChatListing(id: "claude-code:\(query.isEmpty ? "all" : query)", title: query.isEmpty ? "Any" : query,
                                        harness: "claude", cwd: "/p", status: "idle", updatedAt: nil, archived: false,
                                        origin: .index(key: "claude-code:x", session: nil, resume: "adopt"))
            return AgentChatPage(chats: [chat], nextCursor: "i:next")
        }
        func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab { throw CancellationError() }
        func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace { throw CancellationError() }
        func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing { chat }
        func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab { throw CancellationError() }
        func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}
    }

    @Test func aMacThatSearchesIsAskedForTheQuery() async {
        let chats = Chats(searches: true)
        let model = AgentChatsModel(macID: "m", backend: chats, memory: nil)
        model.pause = { _ in }
        await model.load()
        model.query = "anchor"
        await model.searchChanged()
        #expect(chats.asked.last?.query == "anchor")
        #expect(chats.asked.last?.cursor == nil)
        #expect(model.visible.map(\.title) == ["anchor"])
        // Older pages of a search stay the search's.
        await model.loadMore()
        #expect(chats.asked.last?.query == "anchor")
        #expect(chats.asked.last?.cursor == "i:next")
        model.query = ""
        await model.searchChanged()
        #expect(chats.asked.last?.query == "")
    }

    @Test func anOlderMacFiltersTheRowsReadAndAsksNothing() async {
        let chats = Chats(searches: false)
        let model = AgentChatsModel(macID: "m", backend: chats, memory: nil)
        model.pause = { _ in }
        await model.load()
        let asked = chats.asked.count
        model.query = "nothing"
        await model.searchChanged()
        #expect(chats.asked.count == asked)
        #expect(model.visible.isEmpty)
    }

    @Test func aChatNoSessionRunsHasNothingToArchiveOrStop() {
        let indexed = AgentChatListing(id: "codex:z", title: nil, harness: "codex", cwd: "/", status: "idle", updatedAt: nil,
                                       archived: false, origin: .index(key: "codex:z", session: nil, resume: "argv"))
        #expect(indexed.sessionID == nil)
        let running = AgentChatListing(id: "codex:z", title: nil, harness: "codex", cwd: "/", status: "running", updatedAt: nil,
                                       archived: false, origin: .index(key: "codex:z", session: "sess-9", resume: "adopt"))
        #expect(running.sessionID == "sess-9")
        let session = AgentChatListing(id: "sess-1", title: nil, harness: "claude", cwd: "/", status: "idle", updatedAt: nil, archived: false)
        #expect(session.sessionID == "sess-1")
    }
}
#endif
