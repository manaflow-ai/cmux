#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// CHATS-LIVE (acceptance.md, Amendment 2026-12-01): Agent Chats updates while it is open. Before,
/// the list read the Mac's pages once and then never again until a pull or a reopen (Aziz: "this is
/// bad"), so a chat's Working and Needs-you dots and a chat started on the Mac never showed while
/// it was open. Now the rows the Mac tells this phone about take their new state in place, by id
/// (O(changed): one lookup per chat told, never a read of every row), and a chat started on the Mac
/// reads the newest page once, merged over the head, where the list counts it (SH-11).
@MainActor
@Suite struct AgentChatsLiveListTests {
    static func chat(_ id: String, status: String = "idle", updated: Double = 1000) -> AgentChatListing {
        AgentChatListing(id: id, title: id, harness: "claude", cwd: "/p", status: status,
                         updatedAt: Date(timeIntervalSince1970: updated), archived: false)
    }

    static func live(_ id: String, status: String, updated: Double = 2000, local: Bool = true, archived: Bool = false) -> AgentChatLive {
        AgentChatLive(id: id, title: id, status: status, updatedAt: Date(timeIntervalSince1970: updated), lastPrompt: nil,
                      archived: archived, local: local)
    }

    /// A Mac whose acpmux tells this phone about chats as they change.
    final class LiveBackend: AgentChatsBackend {
        var pages: [String?: AgentChatPage] = [:]
        var revision = 0
        /// Which chat each revision was about (nil: a page or a whole list).
        var told: [String?] = []
        var held: [String: AgentChatLive] = [:]
        var firstPageReads = 0
        var lookups = 0
        /// Holds the next first page until the test lets it go.
        var holdsFirstPage = false
        var gate: CheckedContinuation<Void, Never>?
        /// Holds the next older page until the test lets it go.
        var holdsOlderPage = false
        var olderGate: CheckedContinuation<Void, Never>?

        func tell(_ live: AgentChatLive) {
            held[live.id] = live
            told.append(live.id)
            revision += 1
        }

        func purge(_ id: String) {
            held[id] = nil
            told.append(id)
            revision += 1
        }

        func canListAgentChats(on macID: String) -> Bool { true }
        func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
            if cursor == nil {
                firstPageReads += 1
                if holdsFirstPage { await withCheckedContinuation { gate = $0 } }
            } else if holdsOlderPage {
                holdsOlderPage = false
                await withCheckedContinuation { olderGate = $0 }
            }
            return pages[cursor] ?? AgentChatPage(chats: [], nextCursor: nil)
        }
        func agentChatsRevision(on macID: String) -> Int { revision }
        func agentChatChanges(on macID: String, since revision: Int) -> AgentChatChanges {
            let after = told.suffix(max(0, self.revision - revision))
            if after.contains(where: { $0 == nil }) { return AgentChatChanges(revision: self.revision, ids: nil) }
            return AgentChatChanges(revision: self.revision, ids: Set(after.compactMap { $0 }))
        }
        func liveAgentChat(_ id: String, on macID: String) -> AgentChatLive? {
            lookups += 1
            return held[id]
        }
        func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace { throw WorkspaceCreationError("no") }
        func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing { chat }
        func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}
    }

    /// A list of `count` chats `c0`…, loaded (the first page holds them all and says there is more).
    static func loaded(_ count: Int = 3) async -> (AgentChatsModel, LiveBackend) {
        let backend = LiveBackend()
        backend.pages[nil] = AgentChatPage(chats: (0..<count).map { chat("c\($0)") }, nextCursor: "p2")
        let model = AgentChatsModel(macID: "mac-1", backend: backend, memory: nil)
        await model.load()
        return (model, backend)
    }

    /// A chat starting to work on the Mac shows its Working dot (and then Needs you) in place,
    /// without a pull; no other row is read, and no row moves.
    @Test func aChatsDotChangesWithoutAPull() async {
        let (model, backend) = await Self.loaded()
        backend.tell(Self.live("c1", status: "running"))
        model.liveChanged()
        #expect(model.chats.map(\.id) == ["c0", "c1", "c2"], "a live change moved a row")
        #expect(model.chats[1].status == "running", "the Working dot never showed while the list was open")
        backend.tell(Self.live("c1", status: "waiting", updated: 3000))
        model.liveChanged()
        #expect(model.chats[1].status == "waiting", "Needs you never showed while the list was open")
        #expect(backend.firstPageReads == 1, "a change to a listed chat read the list again")
    }

    /// A burst the list hears as one change (SwiftUI draws the follower once a frame) costs one
    /// lookup per distinct chat told, not one per row shown or per notice.
    @Test func aBurstPatchesOnlyTheChatsItTold() async {
        let (model, backend) = await Self.loaded(500)
        for n in 0..<50 { backend.tell(Self.live("c\(n % 3)", status: n % 2 == 0 ? "running" : "waiting", updated: 2000 + Double(n))) }
        backend.lookups = 0
        model.liveChanged()
        #expect(backend.lookups == 3, "patched \(backend.lookups) rows for 3 chats told")
        // The last notice for c1 (n = 49) said waiting: the last one told wins.
        #expect(model.chats[1].status == "waiting")
        #expect(model.chats.count == 500)
    }

    /// A chat started on the Mac reads the newest page once and lands at the top, where the list
    /// counts it for a reader below; the older pages read before stay.
    @Test func aChatStartedOnTheMacShowsAtTheTop() async {
        let (model, backend) = await Self.loaded()
        backend.pages[nil] = AgentChatPage(chats: [Self.chat("new", status: "running", updated: 5000), Self.chat("c0"), Self.chat("c1")],
                                           nextCursor: "p2")
        backend.tell(Self.live("new", status: "running", updated: 5000))
        model.liveChanged()
        await model.headRead?.value
        #expect(model.chats.map(\.id) == ["new", "c0", "c1", "c2"], "the chat started on the Mac never showed")
        #expect(backend.firstPageReads == 2)
    }

    /// A chat the list leaves out (a subagent's session, a side chat: acpmux lists only top-level
    /// chats) is read for once, then never again however often it changes.
    @Test func aChatTheListLeavesOutIsReadForOnce() async {
        let (model, backend) = await Self.loaded()
        for n in 0..<5 {
            backend.tell(Self.live("sub", status: "running", updated: 2000 + Double(n)))
            model.liveChanged()
            await model.headRead?.value
        }
        #expect(backend.firstPageReads == 2, "a chat the list leaves out read the list \(backend.firstPageReads - 1) times")
        #expect(!model.chats.contains { $0.id == "sub" })
    }

    /// Another machine's chat (an acpmux peer's) is never this Mac's list's: it reads nothing.
    @Test func aPeersChatReadsNothing() async {
        let (model, backend) = await Self.loaded()
        backend.tell(Self.live("peer", status: "running", local: false))
        model.liveChanged()
        await model.headRead?.value
        #expect(backend.firstPageReads == 1)
    }

    /// A state older than the row (a notice that went out before the page was built) never takes
    /// the row back.
    @Test func anOlderStateNeverTakesARowBack() async {
        let (model, backend) = await Self.loaded()
        backend.tell(Self.live("c0", status: "running", updated: 500))
        model.liveChanged()
        #expect(model.chats[0].status == "idle")
    }

    /// A chat purged on the Mac leaves the list.
    @Test func aChatPurgedOnTheMacLeaves() async {
        let (model, backend) = await Self.loaded()
        backend.purge("c1")
        model.liveChanged()
        #expect(model.chats.map(\.id) == ["c0", "c2"])
    }

    /// Archived on the Mac while the list is open: the row moves to Archived.
    @Test func aChatArchivedOnTheMacMovesToArchived() async {
        let (model, backend) = await Self.loaded()
        backend.tell(Self.live("c2", status: "idle", archived: true))
        model.liveChanged()
        #expect(model.visible.map(\.id) == ["c0", "c1"])
        model.scope = .archived
        #expect(model.visible.map(\.id) == ["c2"])
    }

    /// A change told while the first page is read is laid over it once it lands.
    @Test func aChangeToldWhileThePageLoadsIsLaidOverIt() async throws {
        let backend = LiveBackend()
        backend.pages[nil] = AgentChatPage(chats: [Self.chat("c0"), Self.chat("c1")], nextCursor: nil)
        backend.holdsFirstPage = true
        let model = AgentChatsModel(macID: "mac-1", backend: backend, memory: nil)
        let loading = Task { await model.load() }
        for _ in 0..<1000 where backend.gate == nil { await Task.yield() }
        let gate = try #require(backend.gate)
        backend.tell(Self.live("c1", status: "waiting"))
        gate.resume()
        await loading.value
        #expect(model.chats.map(\.status) == ["idle", "waiting"])
    }

    /// A page or a whole list landing on the phone (no chat named) has every row shown take the
    /// state held for it; a row the backend holds nothing for stays.
    @Test func aPageLandingRefreshesEveryRowShown() async {
        let (model, backend) = await Self.loaded()
        backend.held["c0"] = Self.live("c0", status: "running")
        backend.told.append(nil)
        backend.revision += 1
        model.liveChanged()
        #expect(model.chats.map(\.status) == ["running", "idle", "idle"])
        #expect(model.chats.count == 3)
    }
    /// #72478 review, High: an older chat told while still older than the newest page (viewed or
    /// attached on the Mac, a backfilled row) reads nothing, and is not left out for good: when it
    /// works again on the Mac (dated newest) it reads the newest page and shows at the top while the
    /// list is open. Before, the first notice read the page, didn't find the chat and left it out
    /// for good, so the resumed chat never showed (and every backfilled row cost a 100-row read).
    @Test func anOlderChatToldThenResumedShowsAtTheTop() async {
        let (model, backend) = await Self.loaded()
        backend.tell(Self.live("Y", status: "idle", updated: 10))
        model.liveChanged()
        await model.headRead?.value
        #expect(backend.firstPageReads == 1, "a chat older than the newest page read the newest page")
        backend.pages[nil] = AgentChatPage(chats: [Self.chat("Y", status: "running", updated: 9000), Self.chat("c0"), Self.chat("c1")],
                                           nextCursor: "p2")
        backend.tell(Self.live("Y", status: "running", updated: 9000))
        model.liveChanged()
        await model.headRead?.value
        #expect(model.chats.first?.id == "Y", "the older chat resumed on the Mac never showed")
        #expect(model.chats.first?.status == "running")
        #expect(backend.firstPageReads == 2)
    }

    /// #72478 review, Med: a backfill batch naming many older chats (a cold connect, readRest)
    /// costs no read of the newest page.
    @Test func aBackfillOfOlderChatsReadsNothing() async {
        let (model, backend) = await Self.loaded()
        for n in 0..<500 { backend.tell(Self.live("old\(n)", status: "idle", updated: 900 - Double(n))) }
        model.liveChanged()
        await model.headRead?.value
        #expect(backend.firstPageReads == 1, "a backfill of older chats read the newest page \(backend.firstPageReads - 1) times")
        #expect(model.chats.map(\.id) == ["c0", "c1", "c2"])
    }

    /// #72478 review, Med: a read of the newest page for a new chat puts only that chat on top. A
    /// listed chat that started working (patched in place earlier) keeps its place, so no row the
    /// reader sees moves for it and the list counts one new chat, not every chat that changed.
    @Test func aLiveHeadReadMovesNoListedRow() async {
        let (model, backend) = await Self.loaded()
        backend.tell(Self.live("c2", status: "running", updated: 4000))
        model.liveChanged()
        backend.pages[nil] = AgentChatPage(chats: [Self.chat("new", status: "running", updated: 5000),
                                                   Self.chat("c2", status: "running", updated: 4000), Self.chat("c0")],
                                           nextCursor: "p2")
        backend.tell(Self.live("new", status: "running", updated: 5000))
        model.liveChanged()
        await model.headRead?.value
        #expect(model.chats.map(\.id) == ["new", "c0", "c1", "c2"], "a live read re-sorted the rows listed")
        #expect(model.chats[3].status == "running")
    }

    /// #72478 review, Low: a chat told while the older page holding it is read takes the told state
    /// once the page lands, not the page's older one.
    @Test func aChatToldWhileItsOlderPageLoadsTakesItsState() async throws {
        let (model, backend) = await Self.loaded()
        backend.pages["p2"] = AgentChatPage(chats: [Self.chat("c3", updated: 800)], nextCursor: nil)
        backend.holdsOlderPage = true
        let loading = Task { await model.loadMore() }
        for _ in 0..<1000 where backend.olderGate == nil { await Task.yield() }
        let gate = try #require(backend.olderGate)
        backend.tell(Self.live("c3", status: "waiting", updated: 900))
        model.liveChanged()
        gate.resume()
        await loading.value
        await model.headRead?.value
        #expect(model.chats.map(\.id) == ["c0", "c1", "c2", "c3"])
        #expect(model.chats[3].status == "waiting", "the chat kept the older page's state")
    }
}
#endif
