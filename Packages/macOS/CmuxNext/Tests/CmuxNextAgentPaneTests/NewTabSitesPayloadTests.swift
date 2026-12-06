@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The New Tab page completes short text ("gm") from the sites the host sends (`newTab.omnibar.sites`,
/// webviews newtab/siteCompletion.ts): one row per host, typed visits weighted, the page's weight order.
@MainActor @Suite
struct NewTabSitesPayloadTests {
    static let now = Date(timeIntervalSince1970: 1_796_000_000)
    static func day(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    @Test func typedVisitsLeadAndEachSiteKeepsItsCounts() throws {
        let sites = AgentPaneOmnibar.sites(of: [
            (host: "google.com", http: false, typed: 0, visits: 30, last: Self.day(0.1)),
            (host: "gmail.com", http: false, typed: 3, visits: 6, last: Self.day(0.5)),
            (host: "localhost:5173", http: true, typed: 1, visits: 1, last: Self.day(2)),
        ], now: Self.now)

        #expect(sites.map(\.host) == ["gmail.com", "google.com", "localhost:5173"])
        let gmail = try #require(sites.first)
        #expect(gmail.typed == 3 && gmail.visits == 6 && gmail.http == nil)
        #expect(gmail.last == Self.day(0.5).timeIntervalSince1970 * 1_000)
        #expect(sites.last?.http == true)
    }

    @Test func aMonthHalvesAVisitsWeight() {
        let sites = AgentPaneOmnibar.sites(of: [
            (host: "old.example", http: false, typed: 0, visits: 10, last: Self.day(60)),
            (host: "new.example", http: false, typed: 0, visits: 3, last: Self.day(0)),
        ], now: Self.now)
        // 10 visits two months old weigh 2.5, under 3 of today.
        #expect(sites.map(\.host) == ["new.example", "old.example"])
    }

    @Test func thePageGetsTheSitesInItsOmnibar() throws {
        let bar = AgentPaneOmnibar(sites: [.init(host: "gmail.com", typed: 2, visits: 5, last: 1_000)])
        let reply = try #require(bar.reply["sites"] as? [[String: Any]])
        #expect(reply.first?["host"] as? String == "gmail.com")
        #expect(reply.first?["typed"] as? Int == 2)
        #expect(reply.first?["http"] == nil)
        let local = try #require(AgentPaneOmnibar(sites: [.init(host: "localhost:3000", typed: 1, visits: 1, last: 1, http: true)]).reply["sites"] as? [[String: Any]])
        #expect(local.first?["http"] as? Bool == true)
        let decoded = try JSONDecoder().decode(AgentPaneOmnibar.self, from: JSONEncoder().encode(bar))
        #expect(decoded.sites == bar.sites)
    }

    @Test func atMostTwoHundredSites() {
        let many = (0..<300).map { (host: "site\($0).example", http: false, typed: 0, visits: 1, last: Self.now) }
        #expect(AgentPaneOmnibar.sites(of: many, now: Self.now).count == AgentPaneOmnibar.maximumSites)
    }
}
