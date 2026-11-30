import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// "Agents on this site" (RFD 0125 D9) at the top of the Page Info main page: drawn only when a lease is
/// live, one row per lease whose click revokes it, and the site's default for other agents.
@MainActor
struct PageInfoAgentRowsTests {
    @MainActor
    private final class Sent {
        var commands: [PageInfoCommand] = []
    }

    static let twoLeases = PageInfoAgents(rows: [
        PageInfoAgents.Row(id: "grant-1", holder: "codex-review", tier: "read", expiresInMs: 25 * 60_000),
        PageInfoAgents.Row(id: "grant-2", holder: "claude-lane-4", tier: "act", expiresInMs: 7_380_000),
    ], siteDefault: .ask)

    private func page(_ agents: PageInfoAgents?, style: PageInfoAgentStyle = .rows, sent: Sent = Sent()) -> NSView {
        let model = PageInfoModel()
        model.site = PageInfoSite(url: URL(string: "https://example.com/a"), kind: .web(.secure))
        model.agents = agents
        model.agentStyle = style
        return PageInfoPages(model: model, send: { sent.commands.append($0) }).build()
    }

    private func find(_ id: String, in view: NSView) -> PageInfoRowView? {
        if let found = view as? PageInfoRowView, found.identifier?.rawValue == id { return found }
        return view.subviews.lazy.compactMap { self.find(id, in: $0) }.first
    }

    private func texts(_ view: NSView) -> [String] {
        ((view as? NSTextField).map { [$0.stringValue] } ?? []) + view.subviews.flatMap(texts)
    }

    @Test func noLeaseDrawsNoSection() {
        for agents in [nil, PageInfoAgents(rows: [], siteDefault: .ask)] {
            let main = page(agents)
            #expect(find("pageInfo.agents.default", in: main) == nil)
            #expect(!texts(main).contains(PageInfoStrings.agentsHeader))
        }
    }

    @Test func eachLeaseIsARowWhoseClickRevokesIt() throws {
        let sent = Sent()
        let main = page(Self.twoLeases, sent: sent)
        #expect(texts(main).contains(PageInfoStrings.agentsHeader))
        try #require(find("pageInfo.agent.grant-2", in: main)).activate()
        try #require(find("pageInfo.agent.grant-1", in: main)).activate()
        #expect(sent.commands == [.revokeGrant(id: "grant-2"), .revokeGrant(id: "grant-1")])
        #expect(texts(main).contains(PageInfoStrings.agentDefault(.ask)))
        // The section sits above the connection row.
        let all = texts(main)
        let header = try #require(all.firstIndex(of: PageInfoStrings.agentsHeader))
        let security = try #require(all.firstIndex(of: PageInfoStrings.secureSummary))
        #expect(header < security)
    }

    @Test func theThreeLooksPlaceTheDefaultAndTier() {
        let caption = page(Self.twoLeases, style: .captionDefault)
        #expect(find("pageInfo.agents.default", in: caption) == nil)
        #expect(texts(caption).contains(PageInfoStrings.agentsHeader(default: PageInfoStrings.agentDefault(.ask))))
        let compact = page(Self.twoLeases, style: .compact)
        #expect(!texts(compact).contains(PageInfoStrings.agentsHeader))
        #expect(texts(compact).contains("claude-lane-4 · \(PageInfoStrings.agentTier("act"))"))
        #expect(find("pageInfo.agents.default", in: compact) != nil)
    }

    @Test func aRevokeIsAnInBubbleCommandThatNeedsAWebPage() {
        #expect(PageInfoCommand.revokeGrant(id: "g").action == nil)
        #expect(PageInfoCommand.revokeGrant(id: "g").needsWebPage)
        #expect(Self.twoLeases.revoking("grant-1").rows.map(\.id) == ["grant-2"])
    }

    @Test func timeLeftIsAtLeastAMinute() {
        #expect(PageInfoPages.duration(ms: 0) == PageInfoPages.duration(ms: 60_000))
        #expect(PageInfoPages.duration(ms: 7_380_000) != PageInfoPages.duration(ms: 60_000))
    }
}
