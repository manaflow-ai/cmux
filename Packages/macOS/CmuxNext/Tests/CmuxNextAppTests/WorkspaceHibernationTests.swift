import CmuxNextCompat
import CmuxNextHibernation
import CmuxNextTestSupport
import Foundation
import Testing

/// Workspace hibernation end to end through its host seam (plans/cmux-next/workspace-hibernation-DESIGN.md):
/// a workspace hidden past the setting hibernates once and wakes when shown; the shown one, a first
/// sight and a kept-awake one stay; Hibernate Workspace refuses the shown one; memory pressure
/// hibernates at once what was hidden a while; Keep Awake lasts across launches.
@MainActor @Suite struct WorkspaceHibernationTests {
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    final class Host: WorkspaceHibernationHost {
        var residents: [WorkspaceHibernationResident]
        var shown: Set<String> = []
        var policy = WorkspaceHibernationPlanner.Policy(enabled: true, idleMinutes: 60)
        var hibernatedCalls: [String] = []
        /// Whether the person asked for each flag sent to the daemons, in order.
        var keepAwakeByPerson: [Bool] = []

        init(_ ids: [String]) { residents = ids.map { WorkspaceHibernationResident(workspace: $0) } }

        func hibernationResidents() -> [WorkspaceHibernationResident] { residents }
        func hibernationShownWorkspaces() -> Set<String> { shown }
        func hibernationPolicy() -> WorkspaceHibernationPlanner.Policy { policy }
        func mirrorKeepAwake(_ workspaces: Set<String>, keptAwake: Bool, byPerson: Bool) { keepAwakeByPerson.append(byPerson) }
        func hibernate(workspace: String) {
            hibernatedCalls.append(workspace)
            residents.removeAll { $0.workspace == workspace } // its memory is gone
        }
    }

    /// A deadline that never fires: each test runs its passes itself.
    final class Deadline: WorkspaceHibernationDeadline, @unchecked Sendable { // test-only; touched on the main actor alone
        var isScheduled = false
        func schedule(after delay: Duration, _ action: @escaping @isolated(any) @Sendable () async -> Void) { isScheduled = true }
        func cancel() { isScheduled = false }
    }

    /// Levels the subscriber got (main actor).
    final class Reads {
        var count = 0
    }

    final class Clock {
        var now = WorkspaceHibernationTests.start
        func advance(minutes: Double) { now = now.addingTimeInterval(minutes * 60) }
    }

    static func make(_ ids: [String], suite: String = UUID().uuidString) -> (WorkspaceHibernation, Host, Clock, UserDefaults) {
        let host = Host(ids)
        let clock = Clock()
        let defaults = UserDefaults(testSuiteName: "WorkspaceHibernationTests.\(suite)")!
        let hibernation = WorkspaceHibernation(host: host, keepAwake: WorkspaceKeepAwakeStore(defaults: defaults), deadline: Deadline(),
                                               now: { clock.now })
        return (hibernation, host, clock, defaults)
    }

    /// The host tells the two apart: a pass may not turn it on again where the person turned it off.
    @Test func onlyThePersonsSwitchSendsKeepAwakeAsTheirs() {
        let (hibernation, host, _, _) = Self.make(["a"])
        hibernation.toggleKeepAwake("a")
        hibernation.pass()
        #expect(host.keepAwakeByPerson == [true, false])
    }

    @Test func aWorkspaceHiddenPastTheSettingHibernatesOnceAndWakesWhenShown() {
        let (hibernation, host, clock, _) = Self.make(["a", "b"])
        host.shown = ["a"]
        hibernation.noteShown(["a"])
        host.shown = ["b"] // switched from a to b
        hibernation.noteShown(["b"])
        clock.advance(minutes: 59)
        hibernation.pass()
        #expect(host.hibernatedCalls.isEmpty)
        clock.advance(minutes: 2)
        hibernation.pass()
        #expect(host.hibernatedCalls == ["a"])
        #expect(hibernation.isHibernated("a"))
        hibernation.pass()
        #expect(host.hibernatedCalls == ["a"])
        // Shown again: mounted cold (resident), awake, and its clock starts over.
        host.residents.append(WorkspaceHibernationResident(workspace: "a"))
        host.shown = ["a"]
        hibernation.noteShown(["a"])
        #expect(!hibernation.isHibernated("a"))
        host.shown = ["b"]
        hibernation.noteShown(["b"])
        clock.advance(minutes: 30)
        hibernation.pass()
        #expect(host.hibernatedCalls == ["a"])
    }

    @Test func aFirstSightIsNeverIdleAndOutputKeepsAWorkspaceAwake() {
        let (hibernation, host, clock, _) = Self.make(["quiet", "busy"])
        clock.advance(minutes: 600)
        hibernation.pass() // first sight: the clock starts now
        #expect(host.hibernatedCalls.isEmpty)
        clock.advance(minutes: 50)
        host.residents[1].lastActivity = clock.now // output in "busy"
        clock.advance(minutes: 15)
        hibernation.pass()
        #expect(host.hibernatedCalls == ["quiet"])
    }

    @Test func keepAwakeAndOffKeepEveryWorkspaceAndKeepAwakeLastsAcrossLaunches() {
        let suite = UUID().uuidString
        let (hibernation, host, clock, defaults) = Self.make(["kept", "other"], suite: suite)
        #expect(hibernation.toggleKeepAwake("kept"))
        hibernation.pass()
        clock.advance(minutes: 120)
        host.policy.enabled = false
        hibernation.pass()
        #expect(host.hibernatedCalls.isEmpty)
        host.policy.enabled = true
        hibernation.pass()
        #expect(host.hibernatedCalls == ["other"])
        // The next launch reads the same set.
        #expect(WorkspaceKeepAwakeStore(defaults: defaults).contains("kept"))
        #expect(!hibernation.toggleKeepAwake("kept"))
        #expect(!WorkspaceKeepAwakeStore(defaults: defaults).contains("kept"))
    }

    @Test func hibernateWorkspaceRefusesTheShownOneAndTakesAnyOtherAtOnce() {
        let (hibernation, host, _, _) = Self.make(["shown", "fresh"])
        host.shown = ["shown"]
        hibernation.noteShown(["shown"])
        // What Hibernate Workspace's row reads: off for the shown workspace, on for any other.
        #expect(hibernation.isShown("shown"))
        #expect(!hibernation.isShown("fresh"))
        #expect(throws: WorkspaceHibernationRefusal.shown) { try hibernation.hibernateNow("shown") }
        #expect(throws: Never.self) { try hibernation.hibernateNow("fresh") }
        #expect(host.hibernatedCalls == ["fresh"])
    }

    @Test func criticalPressureHibernatesAtOnceWhatWasHiddenAMinute() {
        let (hibernation, host, clock, _) = Self.make(["a", "b"])
        host.shown = ["a", "b"]
        hibernation.noteShown(["a", "b"])
        host.shown = ["b"]
        hibernation.noteShown(["b"])
        clock.advance(minutes: 2)
        hibernation.pass()
        #expect(host.hibernatedCalls.isEmpty)
        hibernation.pressureDidChange(.critical)
        #expect(host.hibernatedCalls == ["a"])
    }

    /// The kernel may never send this process its pressure event (Nov 4: `normal` for minutes at warning and
    /// critical), so each pass first reads the level (``MemoryPressureEvents/refresh()``) and plans with it in the same pass, once.
    @Test func aPassReadsTheLevelFirstAndPlansWithItOnce() {
        let host = Host(["a", "b"])
        let clock = Clock()
        let source = ManualMemoryPressureSource()
        let events = MemoryPressureEvents(source: source)
        let hibernation = WorkspaceHibernation(host: host, keepAwake: WorkspaceKeepAwakeStore(defaults: UserDefaults(testSuiteName: UUID().uuidString)!),
                                               deadline: Deadline(), memoryPressure: events, now: { clock.now })
        let reads = Reads()
        // What the App's subscriber does: each level reaches the workspace hibernation.
        let registration = events.observe { level in
            reads.count += 1
            hibernation.pressureDidChange(level)
        }
        host.shown = ["a", "b"]
        hibernation.noteShown(["a", "b"])
        host.shown = ["b"]
        hibernation.noteShown(["b"])
        clock.advance(minutes: 2)
        source.level = .critical // the kernel's level; it sent this process no event
        hibernation.pass()
        #expect(hibernation.pressure == .critical, "the pass planned with the stale level")
        #expect(host.hibernatedCalls == ["a"])
        #expect(reads.count == 1, "the pass did not read the level once")
        withExtendedLifetime((events, registration)) {}
    }

    /// A pass that a pressure change starts runs inside that level's delivery, where its reading is handed out only once
    /// the delivery's round ends (`MemoryPressureEvents` never nests deliveries). The kernel's critical event comes while
    /// a read finds normal: the pass plans with normal, the newest reading, so the workspace hidden two minutes stays
    /// awake, and the normal handed out after the round finds it planned. Planning with the critical that started the
    /// pass would have hibernated it (2026-12-02 review).
    @Test func aPassInsideADeliveryPlansWithTheNewestReading() {
        let host = Host(["a", "b"])
        let clock = Clock()
        let source = ManualMemoryPressureSource()
        let events = MemoryPressureEvents(source: source)
        let hibernation = WorkspaceHibernation(host: host, keepAwake: WorkspaceKeepAwakeStore(defaults: UserDefaults(testSuiteName: UUID().uuidString)!),
                                               deadline: Deadline(), memoryPressure: events, now: { clock.now })
        let reads = Reads()
        // What the App's subscriber does: each level reaches the workspace hibernation.
        let registration = events.observe { level in
            reads.count += 1
            hibernation.pressureDidChange(level)
        }
        host.shown = ["a", "b"]
        hibernation.noteShown(["a", "b"])
        host.shown = ["b"]
        hibernation.noteShown(["b"])
        clock.advance(minutes: 2)
        source.level = .normal // what a read finds by the time the pass reads
        source.send(.critical)
        #expect(host.hibernatedCalls.isEmpty, "the pass planned with the critical level that a normal reading replaced")
        #expect(hibernation.pressure == .normal && events.level == .normal, "the hibernation kept an older level")
        #expect(reads.count == 2, "the subscriber did not get critical, then normal once (\(reads.count) levels)")
        withExtendedLifetime((events, registration)) {}
    }
}
