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
        #expect(AgentCardsAhead.order(agent: agent, active: 3) == [2, 4, 0, 6, 7, 8])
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
