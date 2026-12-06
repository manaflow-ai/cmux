@testable import CmuxNextBrowser
import Foundation
import Testing

/// New Tab completes short text ("gm") from the history's sites (BrowserHistorySite): visits summed per host, the
/// latest visit's scheme, summed again only after the history changes.
@MainActor @Suite
struct BrowserHistorySitesTests {
    static let now = Date(timeIntervalSince1970: 1_796_000_000)
    static func day(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }
    static func entry(_ url: String, typed: Int = 0, visits: Int, at days: Double) -> BrowserHistoryEntry {
        BrowserHistoryEntry(url: URL(string: url)!, title: nil, visitCount: visits, typedCount: typed, lastVisit: day(days))
    }

    @Test func oneSitePerHostWithItsVisitsSummed() throws {
        let history = InMemoryBrowserHistory(entries: [
            Self.entry("https://www.gmail.com/", typed: 3, visits: 4, at: 1),
            Self.entry("https://gmail.com/mail/u/0", visits: 2, at: 0.5),
            Self.entry("http://localhost:5173/", typed: 1, visits: 1, at: 2),
            Self.entry("file:///Users/me/notes.txt", typed: 1, visits: 9, at: 0),
            Self.entry("http://[::1]:8080/", visits: 9, at: 0),
        ])
        let sites = Dictionary(uniqueKeysWithValues: history.sites.map { ($0.host, $0) })
        #expect(Set(sites.keys) == ["gmail.com", "localhost:5173"])
        let gmail = try #require(sites["gmail.com"])
        #expect(gmail.typed == 3 && gmail.visits == 6 && gmail.last == Self.day(0.5) && gmail.secure)
        #expect(sites["localhost:5173"]?.secure == false)
    }

    @Test func theLatestVisitsSchemeStands() {
        let history = InMemoryBrowserHistory(entries: [
            Self.entry("https://example.com/a", visits: 1, at: 3),
            Self.entry("http://example.com/b", visits: 1, at: 1),
        ])
        #expect(history.sites.first?.secure == false)
    }

    @Test func aVisitSumsTheSitesAgain() {
        let history = InMemoryBrowserHistory(entries: [Self.entry("https://github.com/", visits: 2, at: 1)])
        #expect(history.sites.first?.visits == 2)
        history.noteTyped(URL(string: "https://github.com/")!)
        history.recordVisit(url: URL(string: "https://github.com/")!, title: nil, at: Self.now)
        #expect(history.sites.first?.visits == 3)
        #expect(history.sites.first?.typed == 1)
        history.removeEntry(for: URL(string: "https://github.com/")!)
        #expect(history.sites.isEmpty)
    }
}
