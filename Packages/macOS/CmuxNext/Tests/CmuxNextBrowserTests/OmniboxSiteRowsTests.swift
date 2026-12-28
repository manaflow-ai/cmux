@testable import CmuxNextBrowser
import Foundation
import Testing

/// A site completes from its first letters by the visits of all its pages (`OmniboxSiteRows`).
struct OmniboxSiteRowsTests {
    private static let now = OmniboxFixtures.now

    private static func index(_ rows: [OmniboxHistoryRow]) async -> OmniboxLocalIndex {
        let index = OmniboxLocalIndex()
        await index.apply([.reset(rows)], now: now)
        return index
    }

    private static func rows(_ index: OmniboxLocalIndex, _ text: String) async -> [BrowserSuggestion] {
        let gate = OmniboxGenerationGate()
        gate.begin(1)
        let query = OmniboxLocalQuery(generation: 1, gate: gate, text: text, resolver: OmniboxResolver(), now: now)
        return await index.run(query) ?? []
    }

    /// The address `text` completes to inline, or nil.
    private static func completion(_ index: OmniboxLocalIndex, _ text: String) async -> String? {
        await rows(index, text).first(where: \.inlineCompletable)?.url.absoluteString
    }

    private static let pages = [
        OmniboxFixtures.row("https://x.com/home", visits: 2),
        OmniboxFixtures.row("https://x.com/swift/status/1", visits: 1),
        OmniboxFixtures.row("https://x.com/explore", visits: 1),
    ]

    @Test func aSiteCompletesByTheVisitsOfAllItsPages() async {
        let index = await Self.index(Self.pages)
        #expect(await Self.completion(index, "x") == "https://x.com/")
        #expect(await Self.completion(index, "x.c") == "https://x.com/")
        #expect(await Self.completion(index, "x.com/h") == nil)
    }

    @Test func fewerThanFourVisitsDoNotCompleteNorAddARow() async {
        let index = await Self.index(Array(Self.pages.dropLast()))
        #expect(await Self.completion(index, "x") == nil)
        #expect(await !Self.rows(index, "x").contains { $0.url.absoluteString == "https://x.com/" })
    }

    @Test func aTypedPageOfTheSiteStillWins() async {
        let index = await Self.index(Self.pages + [OmniboxFixtures.row("https://x.com/messages", visits: 1, typed: 1)])
        #expect(await Self.completion(index, "x") == "https://x.com/messages")
    }

    /// The rows of an empty omnibar are pages that were visited.
    @Test func recentRowsHoldOnlyVisitedPages() async {
        let index = await Self.index(Self.pages)
        #expect(await Set(Self.rows(index, "").map(\.url)) == Set(Self.pages.map(\.url)))
    }

    @Test func aVisitedFrontPageIsOneRowWithItsTitle() async {
        let index = await Self.index(Self.pages + [OmniboxFixtures.row("https://x.com/", "X", visits: 1)])
        let front = await Self.rows(index, "x").filter { $0.url.absoluteString == "https://x.com/" }
        #expect(front.map(\.title) == ["X"])
        #expect(front.first?.inlineCompletable == true)
    }

    @Test func searchesDoNotCountAsVisitsToTheSearchSite() async {
        let searches = (1...9).map { OmniboxFixtures.row("https://www.google.com/search?q=\($0)", visits: 1) }
        let index = await Self.index(searches)
        #expect(await Self.completion(index, "g") == nil)
        await index.apply([.upsert([OmniboxFixtures.row("https://www.google.com/maps", visits: 4)])], now: Self.now)
        #expect(await Self.completion(index, "g") == "https://www.google.com/")
    }

    @Test func httpPagesGiveNoFrontPage() async {
        let index = await Self.index([OmniboxFixtures.row("http://nas.example/a", visits: 5), OmniboxFixtures.row("http://nas.example/b", visits: 5)])
        #expect(await !Self.rows(index, "nas").contains { $0.url.path() == "/" && $0.kind == .history })
    }

    @Test func theCountFollowsVisitsAndRemovals() async {
        let index = await Self.index(Array(Self.pages.dropLast()))
        await index.apply([.upsert([OmniboxFixtures.row("https://x.com/home", visits: 3)])], now: Self.now)
        #expect(await Self.completion(index, "x") == "https://x.com/")
        await index.apply([.remove([Self.pages[1].url])], now: Self.now)
        #expect(await Self.completion(index, "x") == nil)
        await index.apply([.remove([Self.pages[0].url])], now: Self.now)
        #expect(await !Self.rows(index, "x").contains { $0.kind == .history })
    }

    /// Shift-Delete on the offered front page: the history has no such page, and its echo takes the row out.
    @Test func deletingTheOfferedRowTakesItOutUntilTheNextVisit() async throws {
        let index = await Self.index(Self.pages)
        await index.apply([.remove([try #require(URL(string: "https://x.com/"))])], now: Self.now)
        #expect(await !Self.rows(index, "x").contains { $0.url.absoluteString == "https://x.com/" })
        await index.apply([.upsert([OmniboxFixtures.row("https://x.com/home", visits: 4)])], now: Self.now)
        #expect(await Self.completion(index, "x") == "https://x.com/")
    }

    /// The history keeps a page's `http` and `https` addresses as one entry, under the newest address.
    @Test func anHTTPAddressReplacesAndRemovesTheSamePage() async throws {
        let http = OmniboxFixtures.row("http://x.com/home", visits: 5)
        let replaced = await Self.index([OmniboxFixtures.row("https://x.com/home", visits: 4)])
        await replaced.apply([.upsert([http])], now: Self.now)
        #expect(await !Self.rows(replaced, "x").contains { $0.url.absoluteString == "https://x.com/" })
        let removed = await Self.index([OmniboxFixtures.row("https://x.com/home", visits: 4)])
        await removed.apply([.remove([http.url])], now: Self.now)
        #expect(await Self.completion(removed, "x") == nil)
    }

    /// Clearing part of a site's history removes many pages in one change.
    @Test func removingManyPagesLeavesTheSiteAsItsOtherPagesHaveIt() async {
        let older = (1...4).map { OmniboxFixtures.row("https://x.com/\($0)", visits: 1, daysAgo: 5) }
        let newer = (1...50).map { OmniboxFixtures.row("https://www.x.com/new/\($0)", visits: 1) }
        let index = await Self.index(older + newer)
        #expect(await Self.completion(index, "x") == "https://www.x.com/")
        await index.apply([.remove(newer.map(\.url))], now: Self.now)
        #expect(await Self.completion(index, "x") == "https://x.com/")
        await index.apply([.remove(older.map(\.url))], now: Self.now)
        #expect(await !Self.rows(index, "x").contains { $0.kind == .history })
    }

    /// Better matches that may not complete, too few visits or a match inside the host, never hide a site that may.
    @Test func aSiteThatMayCompleteIsFoundBehindOnesThatMayNot() async {
        let recent = (1...3).map { OmniboxFixtures.row("https://xalpha.example/\($0)", visits: 1) }
        let inside = (1...9).map { OmniboxFixtures.row("https://site\($0).xtra.example/a", visits: 900) }
        let older = (1...4).map { OmniboxFixtures.row("https://xbeta.example/\($0)", visits: 1, daysAgo: 5) }
        let index = await Self.index(recent + inside + older)
        #expect(await Self.completion(index, "x") == "https://xbeta.example/")
    }

    private static func overHTTP(_ row: OmniboxHistoryRow) -> OmniboxHistoryRow {
        var row = row
        row.url = URL(string: row.url.absoluteString.replacingOccurrences(of: "https://", with: "http://")) ?? row.url
        return row
    }

    /// Random visits, `http` visits and removals leave the rows a fresh snapshot gives. No row here is a front page: removing one
    /// takes its site out.
    @Test func changesGiveTheRowsOfAFreshSnapshot() {
        var random = SeededGenerator(seed: 7)
        let pages = OmniboxFixtures.rows(300, seed: 7)
        var history: [URL: OmniboxHistoryRow] = [:]
        var kept = OmniboxSiteRows()
        for _ in 0..<2_000 {
            guard var row = pages.randomElement(using: &random) else { return }
            if history[row.url] != nil, Int.random(in: 0...3, using: &random) == 0 {
                history[row.url] = nil
                kept.apply(Bool.random(using: &random) ? .remove([row.url]) : .upsert([Self.overHTTP(row)]), now: Self.now)
            } else {
                row.visitCount = (history[row.url]?.visitCount ?? 1) + 1
                history[row.url] = row
                kept.apply(.upsert([row]), now: Self.now)
            }
        }
        var fresh = OmniboxSiteRows()
        fresh.apply(.reset(Array(history.values)), now: Self.now)
        #expect(!fresh.index.rows.isEmpty)
        #expect(Set(kept.index.rows) == Set(fresh.index.rows))
    }
}
