import CmuxNextBrowser
@testable import CmuxNextBrowserTabs
import CmuxNextDaemon
import Testing

/// `BrowserGrantRows` (RFD 0125 D9): the popover's agent rows from `browser.grant.list`, and nothing
/// while `browser.siteInfo.agentRows` is off.
@MainActor
struct BrowserGrantRowsTests {
    @Test func theAnswerBecomesRowsInTheDaemonsOrder() {
        let answer: JSONValue = .object([
            "site": .string("github.com"),
            "site_default": .string("ask"),
            "grants": .array([
                .object(["id": .string("g1"), "holder": .string("codex"), "tier": .string("read"), "expires_in_ms": .string("60000")]),
                .object(["holder": .string("no id")]),
                .object(["id": .string("g2"), "holder": .string("claude"), "tier": .string("act"), "expires_in_ms": .number(3_600_000)]),
            ]),
        ])
        let agents = BrowserGrantRows.agents(answer)
        #expect(agents.rows.map(\.id) == ["g1", "g2"])
        #expect(agents.rows.last?.tier == "act")
        #expect(agents.rows.last?.expiresInMs == 3_600_000)
        #expect(agents.siteDefault == .ask)
        #expect(BrowserGrantRows.agents(.object(["site_default": .string("odd")])).siteDefault == .ask)
        #expect(BrowserGrantRows.millis(.number(5)) == 5)
    }

    @Test func offReadsNothing() async {
        var asked = false
        let rows = BrowserGrantRows(connection: { asked = true; return nil }, enabled: { false })
        #expect(await rows.agents(onSite: "github.com") == nil)
        #expect(!asked)
    }
}
