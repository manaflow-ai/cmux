@testable import CmuxNextApp
import CmuxNextControl
import Testing

/// What every control snapshot publish runs per session (cmuxterm-hq hang-watch 7b82781818): the host label read
/// up to its first dot, and the qualifiers kept while the sessions and names stay the same.
@MainActor
struct ControlSessionsNamingCostTests {
    @Test func aHostKeepsItsFirstLabel() {
        #expect(ControlSessions.shortHost("cmux-dev-backend-1.us-central1-b.c.example.internal") == "cmux-dev-backend-1")
        #expect(ControlSessions.shortHost(".hidden.example") == "hidden")
        #expect(ControlSessions.shortHost("...") == "...")
        #expect(ControlSessions.shortHost("10.0.0.4") == "10.0.0.4")
        #expect(ControlSessions.shortHost("box.local/main") == "box.local/main")
        #expect(ControlSessions.shortHost("plain") == "plain")
    }

    @Test func aHugeHostCostsItsFirstLabel() {
        let host = "cosmic-gray" + String(repeating: ".example", count: 4 << 20)
        let started = ContinuousClock.now
        for _ in 0..<1_000 { _ = ControlSessions.shortHost(host) }
        #expect(ContinuousClock.now - started < .milliseconds(250))
        #expect(ControlSessions.shortHost(host) == "cosmic-gray")
    }

    @Test func qualifiersFollowTheirCandidates() {
        let one: [ControlSessionNaming.Candidate] = [.init(id: "aaaaaaaa-0000", name: "box"), .init(id: "bbbbbbbb-0000", name: "other")]
        #expect(ControlSessions.qualifiers(one) == ControlSessionNaming.shared.qualifiers(one))
        #expect(ControlSessions.qualifiers(one) == ["aaaaaaaa-0000": "box", "bbbbbbbb-0000": "other"])
        let renamed: [ControlSessionNaming.Candidate] = [.init(id: "aaaaaaaa-0000", name: "box"), .init(id: "bbbbbbbb-0000", name: "box")]
        #expect(ControlSessions.qualifiers(renamed) == ["aaaaaaaa-0000": "box-aaaaaaaa", "bbbbbbbb-0000": "box-bbbbbbbb"])
    }
}
