import Foundation
import Testing
@testable import CmuxMobileSurfaces

/// The app starts, updates and ends one activity per Mac so they show the plan, and leaves alone
/// what it cannot judge (a Mac whose agents it does not read yet).
@Suite struct ActivityDiffTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let studio = MacActivityAttributes(macID: "mac-a", macName: "Studio")

    static func state(_ phase: SurfacePhase, headline: String = "h", ask: ActivityAsk? = nil, at: Date = now) -> MacActivityAttributes.ContentState {
        .init(phase: phase, headline: headline, agent: "Claude", working: phase == .working ? 1 : 0,
              waiting: ask == nil ? 0 : 1, ask: ask, updatedAt: at)
    }

    static func entry(_ state: MacActivityAttributes.ContentState, endsAt: Date? = nil, mac: MacActivityAttributes = studio) -> ActivityPlan.Entry {
        ActivityPlan.Entry(attributes: mac, state: state, endsAt: endsAt, alerts: state.phase == .needsYou || state.phase == .failed)
    }

    @Test func aNewMacStartsAnActivity() {
        let entry = Self.entry(Self.state(.working))
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: [entry]), running: [], knownMacs: ["mac-a"]) == [.request(entry)])
    }

    @Test func aMacThatOnlyFinishedStartsNothing() {
        let entry = Self.entry(Self.state(.done), endsAt: Self.now.addingTimeInterval(600))
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: [entry]), running: [], knownMacs: ["mac-a"]).isEmpty)
    }

    @Test func theSameStateWithANewerClockIsNoUpdate() {
        let entry = Self.entry(Self.state(.working, at: Self.now.addingTimeInterval(30)))
        let running = ActivityDiff.Running(id: "x", macID: "mac-a", state: Self.state(.working))
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: [entry]), running: [running], knownMacs: ["mac-a"]).isEmpty)
    }

    @Test func anAskAlertsOnlyWhenThePhaseChanges() {
        let ask = ActivityAsk(eventID: "p-1", kind: .permission)
        let entry = Self.entry(Self.state(.needsYou, ask: ask))
        let working = ActivityDiff.Running(id: "x", macID: "mac-a", state: Self.state(.working))
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: [entry]), running: [working], knownMacs: []) ==
            [.update(id: "x", state: entry.state, alert: true)])
        // Already asking (another ask's text): an update, no second alert.
        let asking = ActivityDiff.Running(id: "x", macID: "mac-a", state: Self.state(.needsYou, headline: "old", ask: ask))
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: [entry]), running: [asking], knownMacs: []) ==
            [.update(id: "x", state: entry.state, alert: false)])
    }

    @Test func aFinishedMacEndsAfterItsLinger() {
        let ends = Self.now.addingTimeInterval(900)
        let entry = Self.entry(Self.state(.done), endsAt: ends)
        let running = ActivityDiff.Running(id: "x", macID: "mac-a", state: Self.state(.working))
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: [entry]), running: [running], knownMacs: ["mac-a"]) ==
            [.end(id: "x", state: entry.state, at: ends)])
    }

    @Test func aMacLeftOutEndsOnlyWhenTheAppKnowsIt() {
        let running = ActivityDiff.Running(id: "x", macID: "mac-a", state: Self.state(.needsYou))
        // Not read yet (a launch, a link down): the service's push may be what it shows.
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: []), running: [running], knownMacs: []).isEmpty)
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: []), running: [running], knownMacs: ["mac-a"]) ==
            [.end(id: "x", state: nil, at: nil)])
    }

    @Test func aSecondActivityForOneMacEnds() {
        let entry = Self.entry(Self.state(.working))
        let first = ActivityDiff.Running(id: "x", macID: "mac-a", state: Self.state(.working))
        let second = ActivityDiff.Running(id: "y", macID: "mac-a", state: Self.state(.needsYou))
        #expect(ActivityDiff.make(plan: ActivityPlan(entries: [entry]), running: [first, second], knownMacs: []) ==
            [.end(id: "y", state: nil, at: nil)])
    }

    @Test func answeringClearsTheButtonAtOnce() {
        let asked = MacActivityFixture.permission.state(now: Self.now)
        let later = Self.now.addingTimeInterval(5)
        let next = asked.answered(now: later)
        #expect(next.ask == nil)
        #expect(next.phase == .working)
        #expect(next.waiting == 0)
        #expect(next.working == 1)
        #expect(next.headline == "Claude is working")
        #expect(next.startedAt == later)
        let several = MacActivityFixture.severalWaiting.state(now: Self.now).answered(now: later)
        #expect(several.waiting == 2)
        #expect(several.working == 3)
    }
}
