import Foundation
import Testing
@testable import CmuxMobileSurfaces

/// One Live Activity per Mac: the most urgent agent leads, an ask brings its buttons,
/// finished Macs linger then end, and Show previews off keeps agent text off the Lock Screen.
@Suite struct ActivityPlanTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func agent(_ session: String, mac: String = "mac-a", _ phase: SurfacePhase, name: String = "Claude",
                      detail: String? = "Running tests", ago: TimeInterval = 10) -> SurfaceAgent {
        SurfaceAgent(macID: mac, sessionID: session, name: name, workspace: "cmux", phase: phase, detail: detail,
                     startedAt: now.addingTimeInterval(-ago - 60), updatedAt: now.addingTimeInterval(-ago), progress: 0.4)
    }

    static func snapshot(agents: [SurfaceAgent] = [], asks: [SurfaceAsk] = [], previews: Bool = true,
                         connection: SurfaceConnection = .live) -> SurfaceSnapshot {
        SurfaceSnapshot(generatedAt: now, connection: connection, previews: previews,
                        macs: [SurfaceMac(id: "mac-a", name: "Studio", online: true), SurfaceMac(id: "mac-b", name: "Air", online: true)],
                        agents: agents, asks: asks)
    }

    @Test func workingAgentLeadsWithTimerAndProgress() throws {
        let plan = ActivityPlan.make(from: Self.snapshot(agents: [Self.agent("s1", .working), Self.agent("s2", .done)]), now: Self.now)
        let entry = try #require(plan.entries.first)
        #expect(plan.entries.count == 1)
        #expect(entry.attributes == MacActivityAttributes(macID: "mac-a", macName: "Studio"))
        #expect(entry.state.phase == .working)
        #expect(entry.state.headline == "Claude is working")
        #expect(entry.state.detail == "Running tests")
        #expect(entry.state.startedAt != nil)
        #expect(entry.state.progress == 0.4)
        #expect(entry.state.working == 1)
        #expect(entry.endsAt == nil)
        #expect(!entry.alerts)
    }

    @Test func askBringsButtonsAndAlerts() throws {
        let ask = SurfaceAsk(eventID: "e1", macID: "mac-a", sessionID: "s1", kind: .question, agent: "Codex",
                             prompt: "Which branch?\nmore", options: ["main", "dev", "feat", "other"], postedAt: Self.now)
        let plan = ActivityPlan.make(from: Self.snapshot(agents: [Self.agent("s1", .needsYou, name: "Codex")], asks: [ask]), now: Self.now)
        let entry = try #require(plan.entries.first)
        #expect(entry.state.phase == .needsYou)
        #expect(entry.state.headline == "Codex needs you")
        #expect(entry.state.detail == "Which branch?")
        #expect(entry.state.ask == ActivityAsk(eventID: "e1", kind: .question, options: ["main", "dev", "feat"]))
        #expect(entry.state.waiting == 1)
        #expect(entry.alerts)
    }

    @Test func previewsOffShowsNoAgentText() throws {
        let ask = SurfaceAsk(eventID: "e1", macID: "mac-a", kind: .permission, agent: "Claude", prompt: "rm -rf build",
                             allowsAlways: true, postedAt: Self.now)
        let plan = ActivityPlan.make(from: Self.snapshot(asks: [ask], previews: false), now: Self.now)
        let entry = try #require(plan.entries.first)
        #expect(entry.state.detail == nil)
        #expect(entry.state.ask?.options == [])
        #expect(entry.state.ask?.allowsAlways == true)
        #expect(entry.state.headline == "Claude needs you")
    }

    @Test func finishedMacLingersThenEnds() throws {
        let plan = ActivityPlan.make(from: Self.snapshot(agents: [Self.agent("s1", .done, ago: 60)]), now: Self.now)
        let entry = try #require(plan.entries.first)
        #expect(entry.state.phase == .done)
        #expect(entry.state.headline == "Claude finished")
        #expect(entry.state.progress == 1)
        #expect(entry.endsAt == Self.now.addingTimeInterval(-60 + ActivityPlan.doneLinger))
    }

    @Test func staleFinishedTurnsStartNothing() {
        let plan = ActivityPlan.make(from: Self.snapshot(agents: [Self.agent("s1", .done, ago: 3600)]), now: Self.now)
        #expect(plan.entries.isEmpty)
    }

    @Test func signedOutEndsEverything() {
        let plan = ActivityPlan.make(from: Self.snapshot(agents: [Self.agent("s1", .working)], connection: .signedOut), now: Self.now)
        #expect(plan.entries.isEmpty)
    }

    @Test func mostUrgentMacFirstAndCapped() {
        var agents: [SurfaceAgent] = [Self.agent("s1", mac: "mac-a", .working), Self.agent("s2", mac: "mac-b", .failed)]
        for i in 0..<6 { agents.append(Self.agent("x\(i)", mac: "m\(i)", .working)) }
        let plan = ActivityPlan.make(from: Self.snapshot(agents: agents), now: Self.now)
        #expect(plan.entries.count == ActivityPlan.maxActivities)
        #expect(plan.entries.first?.attributes.macID == "mac-b")
        #expect(plan.entries.first?.state.headline == "Claude stopped with an error")
    }

    @Test func severalWorkingAgentsCount() throws {
        let plan = ActivityPlan.make(from: Self.snapshot(agents: [Self.agent("s1", .working), Self.agent("s2", .working, name: "Codex")]), now: Self.now)
        #expect(try #require(plan.entries.first).state.headline == "2 agents working")
    }
}

@Suite struct MacActivityStateDecodingTests {
    /// The service writes Unix seconds and may leave fields out; iOS must never drop its update.
    @Test func decodesServiceState() throws {
        let json = #"{"phase":"needsYou","headline":"An agent needs you","waiting":1,"updatedAt":1800000000,"ask":{"eventID":"e9","kind":"permission"}}"#
        let state = try JSONDecoder().decode(MacActivityAttributes.ContentState.self, from: Data(json.utf8))
        #expect(state.phase == .needsYou)
        #expect(state.updatedAt == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(state.ask == ActivityAsk(eventID: "e9", kind: .permission))
        #expect(state.working == nil)
    }

    @Test func unknownPhaseFallsBack() throws {
        let state = try JSONDecoder().decode(MacActivityAttributes.ContentState.self, from: Data(#"{"phase":"warp"}"#.utf8))
        #expect(state.phase == .working)
        #expect(state.headline == "")
    }

    @Test func roundTripsAppState() throws {
        let state = MacActivityAttributes.ContentState(phase: .working, headline: "Claude is working", startedAt: Date(timeIntervalSinceReferenceDate: 800_000_000),
                                                       progress: 2, working: 1, updatedAt: Date(timeIntervalSinceReferenceDate: 800_000_100))
        let back = try JSONDecoder().decode(MacActivityAttributes.ContentState.self, from: JSONEncoder().encode(state))
        #expect(back == state)
        #expect(back.progress == 1)
    }
}

@Suite struct SurfaceWireTests {
    @Test func routesRoundTrip() {
        for route in [SurfaceRoute.home, .chief(threadID: nil), .chief(threadID: "t 1"), .agent(macID: "m", sessionID: "s"), .ask(eventID: "e")] {
            #expect(SurfaceRoute(url: route.url) == route)
        }
        #expect(SurfaceRoute(url: URL(string: "cmux://other/x")!) == nil)
        #expect(SurfaceRoute(url: URL(string: "cmux://surface/agent?mac=m")!) == nil)
    }

    @Test func cleanedTextTrimsAndCaps() {
        #expect(SurfaceAction.cleaned("  \n ") == nil)
        #expect(SurfaceAction.cleaned(" hi ") == "hi")
        #expect(SurfaceAction.cleaned(String(repeating: "é", count: 3000))?.utf8.count ?? 0 <= SurfaceAction.maxTextBytes)
    }

    @Test func badgePrefersAsks() {
        let ask = SurfaceAsk(eventID: "e", macID: "mac-a", kind: .permission, prompt: "x", postedAt: ActivityPlanTests.now)
        #expect(ActivityPlanTests.snapshot(agents: [ActivityPlanTests.agent("s", .working)], asks: [ask]).badge == SurfaceBadge(phase: .needsYou, count: 1))
        #expect(ActivityPlanTests.snapshot(agents: [ActivityPlanTests.agent("s", .working)]).badge == SurfaceBadge(phase: .working, count: 1))
        #expect(ActivityPlanTests.snapshot().badge == SurfaceBadge(phase: .idle, count: 0))
    }
}
