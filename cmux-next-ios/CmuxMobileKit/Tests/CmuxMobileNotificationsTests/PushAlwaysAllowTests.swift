import Foundation
import Testing
@testable import CmuxMobileNotifications

/// Notifications offer what the Feed offers: every answer the agent sent, Always allow too
/// (T45, Aziz: "Everything should be allowed by default."). The Mac decides; an older Mac that
/// still refuses a lasting grant from a phone says so in its own words.
@Suite struct PushAlwaysAllowTests {
    func permission(_ options: [(String, String)]) -> PushPayload? {
        PushPayload(userInfo: ["cmuxMobile": [
            "v": 2, "mac": "mac-1", "kind": "permission", "eventId": "p-1", "sessionId": "s-1", "permissionId": "perm-1",
            "title": "npm install", "options": options.map { ["id": $0.0, "label": $0.0, "kind": $0.1] },
        ] as [String: Any]])
    }

    @Test func withASingleUseAllowAlwaysAllowIsOfferedToo() throws {
        let both = try #require(permission([("yes", "allow_once"), ("always", "allow_always"), ("no", "reject_once")]))
        #expect(PushActions().plan(for: both).map(\.action) == [.allowOnce, .allowAlways, .deny])
        #expect(try #require(PushReply(payload: both, button: .allowAlways)).action == .allow(optionID: "always"))
        #expect(try #require(PushReply(payload: both, button: .allowOnce)).action == .allow(optionID: "yes"))
        #expect(PushForm(payload: both).rows.map(\.id) == ["yes", "always", "no"])
    }

    @Test func alwaysOnlyPromptsMatchTheFeed() throws {
        let alwaysOnly = try #require(permission([("always", "allow_always"), ("no", "reject_once")]))
        #expect(PushActions().plan(for: alwaysOnly).map(\.action) == [.allowAlways, .deny])
        #expect(try #require(PushReply(payload: alwaysOnly, button: .allowAlways)).action == .allow(optionID: "always"))
        #expect(try #require(PushReply(payload: alwaysOnly, button: .deny)).action == .deny(optionID: "no"))
        var form = PushForm(payload: alwaysOnly)
        #expect(form.rows.map(\.style) == [.allow, .deny])
        #expect(form.tap(form.rows[0]) == .allow(optionID: "always"))
        // Same options as the Feed shows for this request.
        #expect(alwaysOnly.options.map(\.id) == ["always", "no"])
    }

    @Test func theLastingRejectIsOfferedTooAndDenyPicksTheSingleUseOne() throws {
        let p = try #require(permission([("yes", "allow_once"), ("never", "reject_always"), ("no", "reject_once")]))
        #expect(p.options.map(\.id) == ["yes", "never", "no"])
        #expect(PushForm(payload: p).rows.map(\.id) == ["yes", "never", "no"])
        #expect(try #require(PushReply(payload: p, button: .deny)).action == .deny(optionID: "no"))
    }
}
