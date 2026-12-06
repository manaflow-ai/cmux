@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The New Tab page completes short text ("gm") from the sites the host sends (`newTab.omnibar.sites`,
/// webviews newtab/siteCompletion.ts): one row per host, typed visits weighted, the page's weight order.
@MainActor @Suite
struct NewTabSitesPayloadTests {
    static let now = Date(timeIntervalSince1970: 1_796_000_000)
    static func day(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    @Test func oneRowPerHostWithItsVisitsSummedAndTypedFirst() throws {
        let sites = AgentPaneOmnibar.sites(of: [
            (url: URL(string: "https://www.gmail.com/")!, typed: 3, visits: 4, last: Self.day(1)),
            (url: URL(string: "https://gmail.com/mail/u/0")!, typed: 0, visits: 2, last: Self.day(0.5)),
            (url: URL(string: "https://google.com/search?q=x")!, typed: 0, visits: 30, last: Self.day(0.1)),
            (url: URL(string: "http://localhost:5173/")!, typed: 1, visits: 1, last: Self.day(2)),
            (url: URL(string: "file:///Users/me/notes.txt")!, typed: 1, visits: 9, last: Self.day(0)),
        ], now: Self.now)

        #expect(sites.map(\.host) == ["gmail.com", "google.com", "localhost:5173"])
        let gmail = try #require(sites.first)
        #expect(gmail.typed == 3 && gmail.visits == 6)
        #expect(gmail.last == Self.day(0.5).timeIntervalSince1970 * 1_000)
    }

    @Test func aMonthHalvesAVisitsWeight() {
        let sites = AgentPaneOmnibar.sites(of: [
            (url: URL(string: "https://old.example")!, typed: 0, visits: 10, last: Self.day(60)),
            (url: URL(string: "https://new.example")!, typed: 0, visits: 3, last: Self.day(0)),
        ], now: Self.now)
        // 10 visits two months old weigh 2.5, under 3 of today.
        #expect(sites.map(\.host) == ["new.example", "old.example"])
    }

    @Test func thePageGetsTheSitesInItsOmnibar() throws {
        let bar = AgentPaneOmnibar(sites: [.init(host: "gmail.com", typed: 2, visits: 5, last: 1_000)])
        let reply = try #require(bar.reply["sites"] as? [[String: Any]])
        #expect(reply.first?["host"] as? String == "gmail.com")
        #expect(reply.first?["typed"] as? Int == 2)
        let decoded = try JSONDecoder().decode(AgentPaneOmnibar.self, from: JSONEncoder().encode(bar))
        #expect(decoded.sites == bar.sites)
    }

    @Test func atMostTwoHundredSites() {
        let many = (0..<300).map { (url: URL(string: "https://site\($0).example")!, typed: 0, visits: 1, last: Self.now) }
        #expect(AgentPaneOmnibar.sites(of: many, now: Self.now).count == AgentPaneOmnibar.maximumSites)
    }
}
