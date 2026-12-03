#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// CHATS-SEARCH (acceptance.md, gap audit B): Agent Chats' search and its Archived scope are done by
/// the Mac's acpmux over every chat it has (`_acpmux/sessions {query, archived}`). Before, the phone
/// filtered only the pages it held: a search with no match left the list's edge asking for more, so
/// the list read every page of the Mac's chats (100 a page) before it could say "No Results", and an
/// archived chat far down the list showed in Archived only once the pages above it were read.
@MainActor
@Suite struct AgentChatsSearchTests {
    static func chat(_ n: Int, archived: Bool = false, title: String? = nil) -> AgentChatListing {
        AgentChatListing(id: "c\(n)", title: title ?? "Chat number \(n)", harness: "claude", cwd: "/Users/me/src/app\(n % 7)",
                         status: "idle", updatedAt: Date(timeIntervalSince1970: Double(20_000 - n)), archived: archived)
    }

    /// A Mac whose acpmux holds `chats` (newest first) and pages them 100 at a time; with
    /// `searches`, it searches them itself before it pages, as acpmux's `session_list_search.rs` does.
    final class SearchingMac: AgentChatsBackend {
        var chats: [AgentChatListing]
        var searches = true
        var listReads = 0
        var searchReads: [AgentChatSearch] = []
        /// Holds the answer to these words until the test lets it go.
        var held: Set<String> = []
        var gates: [String: CheckedContinuation<Void, Never>] = [:]
        var failsNext = false
        /// The link is down (the Mac asleep): every read is an interruption until it is back.
        var unreachable = false

        init(_ chats: [AgentChatListing]) { self.chats = chats }

        func page(_ rows: [AgentChatListing], _ cursor: String?) -> AgentChatPage {
            let start = cursor.flatMap { Int($0) } ?? 0
            let end = min(rows.count, start + 100)
            return AgentChatPage(chats: Array(rows[start..<end]), nextCursor: end < rows.count ? String(end) : nil)
        }

        func canListAgentChats(on macID: String) -> Bool { true }
        func agentChats(on macID: String, cursor: String?) async throws -> AgentChatPage {
            listReads += 1
            if unreachable { throw ConnectionInterrupted() }
            return page(chats, cursor)
        }
        func searchesAgentChats(on macID: String) -> Bool { searches }
        func agentChats(on macID: String, matching search: AgentChatSearch, cursor: String?) async throws -> AgentChatPage {
            searchReads.append(search)
            if held.contains(search.query) { await withCheckedContinuation { gates[search.query] = $0 } }
            if unreachable { throw ConnectionInterrupted() }
            if failsNext {
                failsNext = false
                throw WorkspaceCreationError("The Mac didn't answer", isForPerson: true)
            }
            let scope: AgentChatScope = search.archived ? .archived : .chats
            return page(AgentChatListing.filter(chats, scope: scope, query: search.query), cursor)
        }
        func openAgentChat(_ chat: AgentChatListing, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func openAgentChatInNewWorkspace(_ chat: AgentChatListing, on macID: String) async throws -> Workspace { throw WorkspaceCreationError("no") }
        func setAgentChatArchived(_ chat: AgentChatListing, archived: Bool, on macID: String) async throws -> AgentChatListing {
            var now = chat
            now.archived = archived
            return now
        }
        func openChatFolderInTerminal(_ tab: WorkspaceTab, in workspace: Workspace) async throws -> WorkspaceTab { throw WorkspaceCreationError("no") }
        func stopAgentChat(_ chat: AgentChatListing, on macID: String) async throws {}

        // What the Mac told this phone live (CHATS-LIVE).
        var revision = 0
        var told: Set<String> = []
        var live: [String: AgentChatLive] = [:]
        func agentChatsRevision(on macID: String) -> Int { revision }
        func agentChatChanges(on macID: String, since: Int) -> AgentChatChanges { AgentChatChanges(revision: revision, ids: told) }
        func liveAgentChat(_ id: String, on macID: String) -> AgentChatLive? { live[id] }
        /// The Mac tells this phone chat `id` changed to `state` (nil: it went).
        func tell(_ id: String, _ state: AgentChatLive?) {
            revision += 1
            told = [id]
            live[id] = state
        }
    }

    /// Ten thousand chats; c3 and c9995 archived, c7 about the ledger, c9 about LED lights, c9990
    /// the one needle near the oldest end.
    static func mac() -> SearchingMac {
        var chats = (0..<10_000).map { chat($0) }
        chats[3].archived = true
        chats[9_995].archived = true
        chats[7].title = "Refactor the ledger"
        chats[9].title = "LED lights"
        chats[9_990].title = "Find the Needle"
        return SearchingMac(chats)
    }

    /// The list opened (its first page read), typing with no pause (the test's clock).
    static func opened(_ mac: SearchingMac) async -> AgentChatsModel {
        let model = AgentChatsModel(macID: "mac-1", backend: mac, memory: nil)
        model.pause = { _ in }
        await model.load()
        return model
    }

    /// The list as ``PagedList`` reads it: while its edge says more and the rows shown end on screen
    /// (an empty list always does), the next page. The pages asked for.
    static func scroll(_ model: AgentChatsModel) async -> Int {
        var asks = 0
        while model.edge == .more, asks < 200 {
            await model.loadMore()
            asks += 1
        }
        return asks
    }

    @Test func aSearchWithNoMatchSaysNoResultsAfterOneRoundTrip() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.query = "zebra"
        await model.searchOnMac()
        let asked = await Self.scroll(model)
        #expect(model.visible.isEmpty)
        #expect(model.edge == .end, "the list still looks for a match")
        #expect(asked == 0 && mac.listReads == 1, "the search read \(mac.listReads - 1) pages of the list to find none")
        #expect(mac.searchReads == [AgentChatSearch(query: "zebra", archived: false)])
    }

    @Test func aMatchFarDownTheListShowsAtOnce() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.query = "  NEEDLE  "
        await model.searchOnMac()
        #expect(model.visible.map(\.id) == ["c9990"])
        #expect(model.edge == .end)
        #expect(mac.listReads == 1)
        #expect(mac.searchReads.map(\.query) == ["NEEDLE"])
    }

    /// "led" is asked, then "ledger" before "led"'s answer comes: "ledger"'s answer shows, and
    /// "led"'s, landing after it, is dropped.
    @Test func theLatestQueryWins() async throws {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        mac.held = ["led"]
        model.query = "led"
        let older = Task { await model.searchOnMac() }
        for _ in 0..<1000 where mac.gates["led"] == nil { await Task.yield() }
        let gate = try #require(mac.gates["led"])
        #expect(model.edge == .loading, "the list read its own pages while the Mac searched")
        model.query = "ledger"
        await model.searchOnMac()
        #expect(model.visible.map(\.id) == ["c7"])
        gate.resume()
        await older.value
        #expect(model.found?.search.query == "ledger")
        #expect(model.visible.map(\.id) == ["c7"], "an older search's answer replaced the newer one's")
        #expect(mac.listReads == 1)
    }

    /// "led" answered, "ledg" asked, then back to "led" before "ledg"'s answer (here a failure)
    /// comes: "led"'s answer stays and the edge ends; "ledg"'s, landing after, is dropped.
    @Test func backToAnAnsweredQueryDropsTheOneTypedSince() async throws {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.query = "led"
        await model.searchOnMac()
        let led = model.visible.map(\.id)
        mac.held = ["ledg"]
        model.query = "ledg"
        let typed = Task { await model.searchOnMac() }
        for _ in 0..<1000 where mac.gates["ledg"] == nil { await Task.yield() }
        let gate = try #require(mac.gates["ledg"])
        model.query = "led"
        await model.searchOnMac()
        mac.failsNext = true
        gate.resume()
        await typed.value
        #expect(model.found?.search.query == "led")
        #expect(model.visible.map(\.id) == led)
        #expect(model.edge == .end, "the list loads forever after going back to an answered query")
    }

    /// While the search's first page is on its way, the list's edge loads: no page of the list is
    /// read to look for a match.
    @Test func aSearchOnItsWayReadsNoPageOfTheList() async throws {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        mac.held = ["needle"]
        model.query = "needle"
        let asking = Task { await model.searchOnMac() }
        for _ in 0..<1000 where mac.gates["needle"] == nil { await Task.yield() }
        let gate = try #require(mac.gates["needle"])
        await model.loadMore()
        #expect(mac.listReads == 1)
        gate.resume()
        await asking.value
        #expect(model.visible.map(\.id) == ["c9990"])
    }

    /// From the keystroke until the screen asks the Mac, the list neither says "No Results" from the
    /// rows it holds nor reads a page of its own: its edge waits for the Mac.
    @Test func aSearchNotAskedYetWaitsForTheMac() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.query = "zebra"
        #expect(model.edge == .loading)
        await model.loadMore()
        #expect(mac.listReads == 1 && mac.searchReads.isEmpty)
        await model.searchOnMac()
        #expect(model.edge == .end && model.visible.isEmpty)
    }

    /// Archived lists the Mac's archived chats, the one near the oldest end too, from one read.
    @Test func theArchivedScopeReadsTheMacsArchivedChats() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.scope = .archived
        await model.searchOnMac()
        let asked = await Self.scroll(model)
        #expect(model.visible.map(\.id) == ["c3", "c9995"])
        #expect(asked == 0 && mac.listReads == 1)
        #expect(mac.searchReads == [AgentChatSearch(query: "", archived: true)])
        // A search keeps its scope.
        model.query = "number 3"
        await model.searchOnMac()
        #expect(model.visible.map(\.id) == ["c3"])
    }

    /// The matches page as the list does: each once, in order, until the Mac says there is no more.
    @Test func aSearchPagesItsMatches() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.query = "app5"
        await model.searchOnMac()
        #expect(model.visible.count == 100)
        #expect(model.edge == .more)
        _ = await Self.scroll(model)
        let ids = model.visible.map(\.id)
        // n % 7 == 5 below 10,000: 1,428 chats (neither archived one is among them).
        #expect(ids.count == 1_428)
        #expect(Set(ids).count == ids.count)
        #expect(ids == mac.chats.filter { $0.cwd.hasSuffix("app5") && !$0.archived }.map(\.id))
        #expect(model.edge == .end)
        #expect(mac.listReads == 1)
    }

    /// The first page failing says so at the edge; its Try Again asks the Mac again.
    @Test func aFailedSearchSaysSoAndTriesAgain() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        mac.failsNext = true
        model.query = "needle"
        await model.searchOnMac()
        guard case .failed = model.edge else {
            Issue.record("a failed search left the edge at \(model.edge)")
            return
        }
        #expect(model.visible.isEmpty)
        await model.loadMore()
        #expect(model.visible.map(\.id) == ["c9990"])
        #expect(model.edge == .end)
    }

    /// A Mac that searches and is asleep: the search says the Mac can't be reached (never "No
    /// Results" from the rows the phone holds), and once the list reads the Mac again, the search is
    /// asked again and its match shows (pair 1 over a real link, 2026-12-03).
    @Test func aSearchWhileTheMacIsUnreachableSaysSoAndIsAskedAgainWhenItIsBack() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        mac.unreachable = true
        model.query = "needle"
        await model.searchOnMac()
        #expect(model.edge == .failed(ConnectionInterrupted.message), "an unreachable Mac read as \(model.edge)")
        #expect(model.visible.isEmpty)
        mac.unreachable = false
        await model.load()
        #expect(model.visible.map(\.id) == ["c9990"])
        #expect(model.edge == .end)
    }

    /// An ask cancelled before the Mac answered, with nothing newer asked (its task ended), offers
    /// Try Again at the edge instead of loading for ever; asked again, the edge loads, then lands.
    @Test func aCancelledAskWithNothingNewerOffersTryAgain() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.pause = { _ in throw CancellationError() }
        model.query = "needle"
        await model.searchOnMac()
        guard case .failed = model.edge else {
            Issue.record("a cancelled ask left the edge at \(model.edge)")
            return
        }
        model.pause = { _ in }
        await model.searchOnMac()
        #expect(model.visible.map(\.id) == ["c9990"])
        #expect(model.edge == .end)
    }

    /// A Mac that can't search (an older acpmux) is asked nothing new: the list filters the rows it
    /// holds and reads its own pages, as before.
    @Test func aMacThatCantSearchFiltersTheRowsItHolds() async {
        let mac = Self.mac()
        mac.searches = false
        let model = await Self.opened(mac)
        model.query = "ledger"
        await model.searchOnMac()
        #expect(mac.searchReads.isEmpty)
        #expect(model.found == nil)
        #expect(model.visible.map(\.id) == ["c7"])
        #expect(model.edge == .more)
    }

    /// Clearing the words shows the list again and lets the matches go; archiving a match moves it
    /// out of the search's scope.
    @Test func clearingTheSearchShowsTheList() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.query = "ledger"
        await model.searchOnMac()
        guard let match = model.visible.first else {
            Issue.record("the search found nothing")
            return
        }
        await model.setArchived(match, true)
        #expect(model.visible.isEmpty)
        model.query = ""
        await model.searchOnMac()
        #expect(model.found == nil)
        // The first page's 100 chats less c3 (archived) and c7 (just archived).
        #expect(model.visible.count == 98)
        #expect(model.edge == .more)
    }

    /// CHATS-LIVE while a search shows: a match takes the state the Mac tells (its Working dot) in
    /// place, and a match told gone leaves; no match moves.
    @Test func aMatchShownFollowsTheMac() async throws {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        model.query = "app5"
        await model.searchOnMac()
        let shown = model.visible.map(\.id)
        let match = try #require(shown.dropFirst(3).first)
        mac.tell(match, AgentChatLive(id: match, title: "Chat number 26", status: "running", updatedAt: nil,
                                      lastPrompt: nil, archived: false, local: true))
        model.liveChanged()
        #expect(model.visible.map(\.id) == shown)
        #expect(model.visible.first { $0.id == match }?.status == "running")
        mac.tell(match, nil)
        model.liveChanged()
        #expect(model.visible.map(\.id) == shown.filter { $0 != match })
    }

    /// A chat told changed while the search's first page is on its way takes that state once the
    /// page lands: the list's live follower consumed the change before there was a match to patch.
    @Test func aChangeToldWhileTheSearchIsAskedLandsOnItsMatch() async throws {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        mac.held = ["needle"]
        model.query = "needle"
        let asking = Task { await model.searchOnMac() }
        for _ in 0..<1000 where mac.gates["needle"] == nil { await Task.yield() }
        let gate = try #require(mac.gates["needle"])
        mac.tell("c9990", AgentChatLive(id: "c9990", title: "Find the Needle", status: "running", updatedAt: nil,
                                        lastPrompt: nil, archived: false, local: true))
        model.liveChanged()
        gate.resume()
        await asking.value
        #expect(model.visible.map(\.id) == ["c9990"])
        #expect(model.visible.first?.status == "running", "the match shows the state from before the change")
    }

    /// The list opened again (or retried) while the screen's search is on its way asks the Mac once.
    @Test func aLoadWhileTheSearchIsAskedDoesNotAskItTwice() async throws {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        mac.held = ["needle"]
        model.query = "needle"
        let asking = Task { await model.searchOnMac() }
        for _ in 0..<1000 where mac.gates["needle"] == nil { await Task.yield() }
        let gate = try #require(mac.gates["needle"])
        await model.load()
        gate.resume()
        await asking.value
        #expect(mac.searchReads.count == 1)
        #expect(model.visible.map(\.id) == ["c9990"])
        // A pull once it was answered asks it again.
        mac.held = []
        await model.load(pulled: true)
        #expect(mac.searchReads.count == 2)
    }

    /// A search typed while the Mac could not search (its link coming back) is asked once the Mac's
    /// list answers again: the edge does not load forever.
    @Test func aSearchTypedWhileTheLinkCameBackIsAskedOnceItIsUp() async {
        let mac = Self.mac()
        let model = await Self.opened(mac)
        mac.searches = false
        model.query = "needle"
        await model.searchOnMac()
        #expect(model.found == nil && mac.searchReads.isEmpty)
        mac.searches = true
        #expect(model.edge == .loading)
        await model.load()
        #expect(mac.searchReads.count == 1)
        #expect(model.visible.map(\.id) == ["c9990"])
        #expect(model.edge == .end)
    }

    /// Stop All Agents counts a working match the Mac found past the pages the list read.
    @Test func stopAllCountsAWorkingMatchPastThePagesRead() async {
        let mac = Self.mac()
        mac.chats[9_990].status = "running"
        let model = await Self.opened(mac)
        #expect(model.activeChats.isEmpty)
        model.query = "needle"
        await model.searchOnMac()
        #expect(model.activeChats.map(\.id) == ["c9990"])
    }

    @Test func theSearchShown() {
        #expect(AgentChatSearch(query: "  ", scope: .chats) == nil)
        #expect(AgentChatSearch(query: "", scope: .archived) == AgentChatSearch(query: "", archived: true))
        #expect(AgentChatSearch(query: " fix \n the  build ", scope: .chats) == AgentChatSearch(query: "fix the build", archived: false))
        // Past what acpmux takes, the whole words that fit are asked (a longer query is refused).
        let long = AgentChatSearch(query: String(repeating: "word ", count: 100), scope: .chats)
        #expect(long?.query.count == 254)
        #expect(AgentChatSearch(query: String(repeating: "x", count: 300), scope: .chats) == nil)
        // Counted as acpmux counts (Unicode scalars): a flag emoji is two.
        let flags = AgentChatSearch(query: String(repeating: "\u{1F1FA}\u{1F1F8} ", count: 100), scope: .chats)
        #expect((flags?.query.unicodeScalars.count ?? 0) <= AgentChatSearch.mostCharacters)
        #expect(flags?.query.unicodeScalars.count == 254)
    }
}
#endif
