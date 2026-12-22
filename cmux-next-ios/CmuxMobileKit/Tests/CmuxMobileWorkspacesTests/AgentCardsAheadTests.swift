// WorkspaceTabsSource and AgentCardRasterizer are iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileAgentChat
@testable import CmuxMobileWorkspaces

/// The first grid of a launch landed with its other chats' cards empty: a chat's card took its
/// transcript and its picture only while the grid showed and rested, so they came about 0.7 s
/// after the zoom (2026-12-15). The cards the grid shows first are read and drawn ahead, while a
/// page shows and rests (`AgentCardsAhead`), one at a time and never under a finger or in a zoom.
@MainActor @Suite(.serialized) struct AgentCardsAheadTests {
    static let page = CGSize(width: 402, height: 874)

    /// The mock workspace (an agent chat, a terminal, a web page) with the terminal on screen.
    /// `history`: the chat has a transcript to read (the mock's), or none ever arrives.
    static func source(clock: any Clock<Duration> = ContinuousClock(), history: Bool = true) throws -> (WorkspaceTabsSource, WorkspaceTab, Workspace) {
        let sessions = AgentSessionDirectory()
        if history {
            sessions.makeSource = { MockAgentSession(summary: $0, sleep: { _ in await Task.yield() }) }
        }
        let source = WorkspaceTabsSource(store: AppStore.mock(tabMemory: .inMemory()), workspaceID: "ws-cmux",
                                         sessions: sessions, clock: clock)
        let workspace = try #require(source.listedWorkspace)
        let agent = try #require(workspace.tabs.first { $0.kind == .agent })
        let terminal = try #require(workspace.tabs.first { $0.kind == .terminal })
        source.selectedTabID = terminal.id
        source.rememberPageSize(page)
        return (source, agent, workspace)
    }

    /// What a built card of another layout asked for last: the template cards ahead are drawn from.
    static func template(_ source: WorkspaceTabsSource, _ feed: AgentCardFeed) {
        let key = AgentCardRasterKey.current(feed, turns: [], colorScheme: .dark, page: page, visibleHeight: 566,
                                             topInset: source.lastInsets.top + 8, bottomInset: 110, scale: 1)
        source.rasterizer.want(feed, key)
    }

    static func read(_ feed: AgentCardFeed) async throws {
        for _ in 0 ..< 400 where feed.store.turns.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!feed.store.turns.isEmpty, "the mock chat is read")
    }

    /// Steps until one does something other than wait for a card's rows to load (a thumbnail
    /// decoding off the main thread).
    static func step(_ source: WorkspaceTabsSource, now: Double) async throws -> AgentCardsAhead.Step {
        var step = source.drawOneCardAhead(now: now)
        for _ in 0 ..< 200 where step == .retry {
            try await Task.sleep(for: .milliseconds(10))
            step = source.drawOneCardAhead(now: now)
        }
        return step
    }

    /// Steps until nothing is left to draw now: the same turns are drawn again when what they
    /// show landed after the picture (a diff), which settles.
    static func settle(_ source: WorkspaceTabsSource, now: Double) async throws -> AgentCardsAhead.Step {
        var step = try await Self.step(source, now: now)
        for _ in 0 ..< 8 where step == .drew { step = try await Self.step(source, now: now) }
        return step
    }

    @Test func theNearestAgentTabsComeFirstWithoutTheActiveOne() {
        let agent = [true, false, true, true, true, false, true, true, true, true]
        #expect(AgentCardsAhead.order(agent: agent, active: 3) == [2, 4, 0, 6, 7, 8, 9], "every agent tab, nearest first")
        #expect(AgentCardsAhead.order(agent: agent, active: 3, limit: 6) == [2, 4, 0, 6, 7, 8])
        #expect(AgentCardsAhead.order(agent: agent, active: 3, limit: 2) == [2, 4])
        #expect(AgentCardsAhead.order(agent: [false, false], active: 0).isEmpty)
        #expect(AgentCardsAhead.order(agent: [true], active: 0).isEmpty)
    }

    @Test func nothingIsDrawnWhenItWouldLoadThePhoneOrNobodyLooks() {
        var conditions = AgentCardsAhead(onScreen: true)
        #expect(conditions.mayRun)
        conditions.gridShown = true
        #expect(!conditions.mayRun)
        conditions = AgentCardsAhead(onScreen: true, sceneActive: false)
        #expect(!conditions.mayRun)
        conditions = AgentCardsAhead(onScreen: true, lowPower: true)
        #expect(!conditions.mayRun)
        conditions = AgentCardsAhead(onScreen: true, hot: true)
        #expect(!conditions.mayRun)
        #expect(!AgentCardsAhead().mayRun)
    }

    @Test func aChangingChatsCardIsDrawnAgainAtMostEveryInterval() {
        #expect(AgentCardsAhead.redrawWait(age: nil) == nil)
        #expect(AgentCardsAhead.redrawWait(age: 3) == AgentCardsAhead.redraw - 3)
        #expect(AgentCardsAhead.redrawWait(age: AgentCardsAhead.redraw) == nil)
    }

    /// One step draws the neighbouring chat's picture from the chat as it is and hands its card
    /// the same turns; a second step finds nothing to do.
    @Test func aRestingPageDrawsItsNeighboursCardOnce() async throws {
        let (source, agent, workspace) = try Self.source()
        let feed = source.cardFeed(agent, workspace)
        Self.template(source, feed)
        try await Self.read(feed)
        // The grid is hidden: the card's own copy did not follow the chat.
        let before = source.rasterizer.renders
        #expect(try await Self.step(source, now: 100) == .drew)
        #expect(source.rasterizer.renders == before + 1)
        let turns = Array(feed.store.turns.suffix(2))
        #expect(feed.turns == turns, "the card shows the chat it was drawn from")
        #expect(feed.raster?.key.turns == turns)
        #expect(!feed.stale)
        // Nothing is left once what the turns show has landed, and nothing more is drawn after.
        #expect(try await Self.settle(source, now: 100.5) == .done)
        let drawn = source.rasterizer.renders
        #expect(source.drawOneCardAhead(now: 101) == .done)
        #expect(source.drawOneCardAhead(now: 200) == .done)
        #expect(source.rasterizer.renders == drawn)
    }

    /// A chat not read yet has nothing to draw: no empty picture, no work.
    @Test func aChatNotReadYetIsNotDrawn() throws {
        let (source, agent, workspace) = try Self.source(history: false)
        let feed = source.cardFeed(agent, workspace)
        try #require(feed.store.turns.isEmpty)
        Self.template(source, feed)
        let before = source.rasterizer.renders
        #expect(source.drawOneCardAhead(now: 1) == .done)
        #expect(source.rasterizer.renders == before)
    }

    /// A card drawn ahead a moment ago waits for its interval when its chat changed again.
    @Test func aCardDrawnAMomentAgoWaits() async throws {
        let (source, agent, workspace) = try Self.source()
        let feed = source.cardFeed(agent, workspace)
        Self.template(source, feed)
        try await Self.read(feed)
        #expect(try await Self.step(source, now: 100) == .drew)
        #expect(try await Self.settle(source, now: 100) == .done)
        // The chat goes on: its newest turn is not the one in the picture.
        let turns = Array(feed.store.turns.suffix(2))
        var older = try #require(feed.raster)
        older.key.turns = Array(turns.dropLast())
        feed.raster = older
        #expect(source.drawOneCardAhead(now: 103) == .wait(AgentCardsAhead.redraw - 3))
        #expect(try await Self.step(source, now: 100 + AgentCardsAhead.redraw) == .drew)
        #expect(feed.raster?.key.turns == turns)
    }

    /// A workspace of `chats` agent chats around one terminal (the tab on screen), its card
    /// pictures kept in a folder of its own.
    static func manyChats(_ chats: Int, clock: any Clock<Duration> = ContinuousClock())
        -> (WorkspaceTabsSource, Workspace, AgentSessionDirectory, AgentCardPictureStore) {
        let sessions = AgentSessionDirectory()
        sessions.accountID = { "acct" }
        sessions.makeSource = { MockAgentSession(summary: $0, sleep: { _ in await Task.yield() }) }
        var tabs = (0 ..< chats).map { WorkspaceTab(id: "t-chat-\($0)", kind: .agent, title: "Chat \($0)", subtitle: "~/code", harness: "codex") }
        tabs.insert(WorkspaceTab(id: "t-zsh", kind: .terminal, title: "zsh"), at: chats / 2)
        let store = AppStore.mock(tabMemory: .inMemory())
        store.workspaces.append(Workspace(id: "ws-many", macID: "mac-studio", title: "many", directory: "~/code", tabs: tabs,
                                          lastActivityAt: Date(), activeTabID: "t-zsh"))
        let pictures = AgentCardPictureStoreTests.store()
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-many", sessions: sessions, clock: clock, cardPictures: pictures)
        source.selectedTabID = "t-zsh"
        source.rememberPageSize(page)
        return (source, source.listedWorkspace ?? store.workspaces[store.workspaces.count - 1], sessions, pictures)
    }

    /// Steps until every card is drawn and what their rows show has landed (a diff or a
    /// thumbnail that lands after a picture draws it again), then until the pictures are written.
    static func drawAll(_ source: WorkspaceTabsSource, now: Double) async throws -> Int {
        var draws = 0
        for round in 0 ..< 6 {
            var step = try await Self.step(source, now: now + Double(round) * 100)
            let before = draws
            while step == .drew, draws < 400 {
                draws += 1
                step = try await Self.step(source, now: now + Double(round) * 100)
            }
            #expect(step == .done)
            if let kept = source.rasterizer.kept {
                for _ in 0 ..< 4000 where !kept.isSettled { try await Task.sleep(for: .milliseconds(5)) }
            }
            if round > 0, draws == before { break }
        }
        return draws
    }

    /// 26 chats, none read yet in this launch: only the nearest few are read and drawn under a
    /// page, nearest the open tab first. No chat past them is read from its Mac for a preview.
    @Test func onlyTheNearestChatsAreReadForTheirCards() async throws {
        let (source, workspace, sessions, _) = Self.manyChats(26)
        let nearest = try #require(workspace.tabs.first { $0.id == "t-chat-12" })
        Self.template(source, source.cardFeed(nearest, workspace))
        // The first step makes the nearest chats' stores; their turns come a moment later.
        _ = source.drawOneCardAhead(now: 100)
        for tab in workspace.tabs {
            guard let store = sessions.existingStore(id: tab.id, macID: workspace.macID) else { continue }
            for _ in 0 ..< 400 where store.turns.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        }
        _ = try await Self.drawAll(source, now: 100)
        let read = workspace.tabs.filter { sessions.existingStore(id: $0.id, macID: workspace.macID) != nil }.map(\.id)
        // The terminal is tab 13 of 27: chats 12 and 13 are beside it, then 11 and 14, 10 and 15.
        #expect(Set(read) == Set((10 ... 15).map { "t-chat-\($0)" }), "the \(AgentCardsAhead.nearest) nearest, no other: \(read)")
        #expect(source.cardsAheadDrawnAt.count == AgentCardsAhead.nearest)
    }

    /// 26 chats already read in this launch (the grid was scrolled through them): every one is
    /// drawn under a page, one a step, nearest the open tab first. Memory keeps its 20 pictures,
    /// the disk all 26, and a picture pushed out of memory is not drawn again.
    @Test func everyChatAlreadyReadIsDrawnNearestFirstWithinMemorysLimit() async throws {
        let (source, workspace, _, pictures) = Self.manyChats(26)
        let chats = workspace.tabs.filter { $0.kind == .agent }
        let feeds = chats.map { source.cardFeed($0, workspace) }
        Self.template(source, feeds[12])
        for feed in feeds { try await Self.read(feed) }
        var order: [String] = []
        var step = try await Self.step(source, now: 100)
        for _ in 0 ..< 400 where step == .drew {
            let drawn = chats.map(\.id).filter { source.cardsAheadDrawnAt[$0] != nil && !order.contains($0) }
            #expect(drawn.count <= 1, "one card a step")
            order += drawn
            step = try await Self.step(source, now: 100)
        }
        #expect(step == .done)
        #expect(Set(order) == Set(chats.map(\.id)), "every chat is drawn: missing \(Set(chats.map(\.id)).subtracting(order))")
        _ = try await Self.drawAll(source, now: 300)
        let index = Dictionary(uniqueKeysWithValues: workspace.tabs.enumerated().map { ($1.id, $0) })
        let distance = order.map { abs((index[$0] ?? 0) - 13) }
        #expect(distance.first == 1 && distance.last == 13, "nearest the open tab first: \(distance)")
        #expect(feeds.filter { $0.raster != nil }.count <= source.rasterizer.limit, "memory keeps its limit")
        #expect(feeds.filter { $0.raster != nil }.count == source.rasterizer.limit)
        #expect(feeds[12].raster != nil && feeds[13].raster != nil, "the nearest stay in memory")
        #expect(feeds[0].raster == nil && feeds[25].raster == nil, "the farthest are on disk only")
        #expect(pictures.usage().count == 26, "the disk keeps them all")
        print("card-pictures-disk: 26 chats \(pictures.usage().bytes) bytes on disk")
        // Nothing is drawn again for the six that are on disk only.
        let renders = source.rasterizer.renders
        #expect(source.drawOneCardAhead(now: 2000) == .done)
        #expect(source.rasterizer.renders == renders)
    }

    /// The pass over many chats stops as the grid starts to show, in the background, in Low
    /// Power Mode and when the phone is hot (`mayRun`), and goes on when a page covers the grid.
    @Test func thePassOverManyChatsStopsForTheGrid() async throws {
        let clock = GridTestClock()
        let (source, workspace, _, _) = Self.manyChats(26, clock: clock)
        let chats = workspace.tabs.filter { $0.kind == .agent }
        let feeds = chats.map { source.cardFeed($0, workspace) }
        Self.template(source, feeds[12])
        for feed in feeds { try await Self.read(feed) }
        source.opened()
        clock.advance(by: AgentCardsAhead.settle)
        for _ in 0 ..< 600 where source.cardsAheadDraws < 3 {
            try await Task.sleep(for: .milliseconds(5))
            clock.advance(by: AgentCardsAhead.retry)
        }
        #expect(source.cardsAheadDraws >= 3)
        // The grid starts to show: no card more, however long it shows.
        source.overviewWillAppear()
        let drawn = source.cardsAheadDraws
        #expect(drawn < 25, "the pass was under way")
        for _ in 0 ..< 20 {
            clock.advance(by: .seconds(1))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(source.cardsAheadDraws == drawn)
        // The app in the background: nothing either.
        source.overviewVisibilityChanged(false)
        source.sceneActiveChanged(false)
        for _ in 0 ..< 20 {
            clock.advance(by: .seconds(1))
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(source.cardsAheadDraws == drawn)
        // Back on a page in the foreground: the pass goes on.
        source.sceneActiveChanged(true)
        clock.advance(by: AgentCardsAhead.settle)
        for _ in 0 ..< 600 where source.cardsAheadDraws == drawn {
            try await Task.sleep(for: .milliseconds(5))
            clock.advance(by: AgentCardsAhead.retry)
        }
        #expect(source.cardsAheadDraws > drawn)
        clock.stop()
    }

    /// The pictures on disk are read ahead of their cards when the page shows, with no chat read:
    /// the first grid of the next launch builds each card with its picture.
    @Test func theNextLaunchReadsThePicturesAheadOfTheGrid() async throws {
        let (source, workspace, sessions, pictures) = Self.manyChats(26)
        let chats = workspace.tabs.filter { $0.kind == .agent }
        let feeds = chats.map { source.cardFeed($0, workspace) }
        Self.template(source, feeds[12])
        for feed in feeds { try await Self.read(feed) }
        _ = try await Self.drawAll(source, now: 100)
        #expect(pictures.usage().count == 26)
        let looks = try #require(feeds[11].raster?.key.looks)

        // The next launch: the same folder, no chat read, no card built.
        let nextSessions = AgentSessionDirectory()
        nextSessions.accountID = { "acct" }
        nextSessions.makeSource = { MockAgentSession(summary: $0, sleep: { _ in await Task.yield() }) }
        let nextStore = AppStore.mock(tabMemory: .inMemory())
        nextStore.workspaces.append(workspace)
        let next = WorkspaceTabsSource(store: nextStore, workspaceID: "ws-many", sessions: nextSessions,
                                       cardPictures: AgentCardPictureStore(directory: pictures.directory))
        next.selectedTabID = "t-zsh"
        next.rememberPageSize(Self.page)
        next.opened()
        let ahead = try #require(next.rasterizer.kept)
        for _ in 0 ..< 2000 where ahead.preloaded.count < next.rasterizer.limit { try await Task.sleep(for: .milliseconds(5)) }
        #expect(ahead.preloaded.count == next.rasterizer.limit, "as many as memory holds, no more")
        #expect(chats.allSatisfy { nextSessions.existingStore(id: $0.id, macID: workspace.macID) == nil }, "no chat is read for it")
        _ = sessions
        // The grid builds a card: its picture is there in the same update, in the looks it was drawn in.
        let nearest = try #require(next.listedWorkspace?.tabs.first { $0.id == "t-chat-12" })
        let feed = next.cardFeed(nearest, try #require(next.listedWorkspace))
        let picture = try #require(feed.raster)
        #expect(picture.key.kept && picture.key.looks == looks)
        #expect(ahead.preloaded.count == next.rasterizer.limit - 1)
        next.screenDisappeared()
    }

    /// The pass waits for the page to rest, and the grid starting to show ends it.
    @Test func thePassWaitsForThePageAndStopsForTheGrid() async throws {
        let clock = GridTestClock()
        let (source, agent, workspace) = try Self.source(clock: clock)
        let feed = source.cardFeed(agent, workspace)
        Self.template(source, feed)
        try await Self.read(feed)
        source.opened()
        for _ in 0 ..< 20 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(source.cardsAheadDraws == 0, "nothing before the page has rested")
        // The grid starts to show: the pass is over, however long the page then rests.
        source.overviewWillAppear()
        clock.advance(by: .seconds(5))
        for _ in 0 ..< 20 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(source.cardsAheadDraws == 0)
        // A page covers the grid again: the card is drawn once the page has rested.
        source.overviewVisibilityChanged(false)
        for _ in 0 ..< 20 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(source.cardsAheadDraws == 0)
        clock.advance(by: AgentCardsAhead.settle)
        // A card whose thumbnail is still decoding is looked at again after `retry`.
        for _ in 0 ..< 400 where source.cardsAheadDraws == 0 {
            try await Task.sleep(for: .milliseconds(5))
            clock.advance(by: AgentCardsAhead.retry)
        }
        #expect(source.cardsAheadDraws >= 1)
        clock.stop()
    }
}
#endif
