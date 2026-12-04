@testable import CmuxNextAccounts
import CmuxNextCloud
import CmuxNextWakeups
import Observation
import os
import Testing

/// Leo, 2026-11-29: "damn weren't we migrating more shit off the main thread we'd better keep hill climbing that as
/// well as just generally finding more efficiency wins where we can fundamentally". The Settings sign-in pick built
/// every listed Cloud machine's link on every Settings pass; at Leo's 650 machines a pass must build none of them
/// while nothing changed, one when one machine changes, and still wake the pass that shows the pick.
@MainActor
struct SettingsCloudClaudeCandidatesTests {
    private nonisolated final class Woke: Sendable { let flag = OSAllocatedUnfairLock(initialState: false) }

    /// One machine's observed state, as each listed machine's session is its own object in the app: a change to one
    /// machine wakes only the entry that read it (one shared dictionary would wake all 650).
    @Observable @MainActor
    final class Machine {
        var status: CloudMachine.Status
        init(status: CloudMachine.Status) { self.status = status }
    }

    @Observable @MainActor
    final class Fleet {
        var ids: Set<String>
        @ObservationIgnored let machines: [String: Machine]
        init(count: Int) {
            let ids = (0..<count).map { String(format: "vm-%04d", $0) }
            self.ids = Set(ids)
            machines = Dictionary(uniqueKeysWithValues: ids.map { ($0, Machine(status: .paused)) })
        }
        func set(_ id: String, _ status: CloudMachine.Status) { machines[id]?.status = status }
    }

    private static func candidates(_ fleet: Fleet) -> SettingsCloudClaudeCandidates {
        SettingsCloudClaudeCandidates(ids: { fleet.ids }, candidate: { id in
            guard let status = fleet.machines[id]?.status else { return nil }
            var record = CloudMachine(id: id, status: status)
            record.createdBy = "user_owner"
            return .init(record: record, status: status, linked: status == .running, supportsLogin: status == .running)
        })
    }

    private static func pick(_ candidates: SettingsCloudClaudeCandidates) -> SettingsCloudClaudeLogin.MachineChoice {
        candidates.pick(["user_owner"], fresh: false) {
            SettingsCloudClaudeLogin.pickMachine($0, owner: "user_owner", personal: true)
        }
    }

    /// Lets the main queue run the change callbacks queued so far (they mark what changed), then runs the rebuild
    /// they scheduled now, as the main queue's next turn would.
    private static func settle(_ candidates: SettingsCloudClaudeCandidates) async {
        await withCheckedContinuation { done in MainDelivery().later { done.resume() } }
        candidates.refresh()
    }

    @Test func aPassAt650MachinesBuildsOnlyWhatChanged() async {
        let fleet = Fleet(count: 650)
        let candidates = Self.candidates(fleet)
        _ = Self.pick(candidates)
        await Self.settle(candidates)
        #expect(candidates.builds == 650, "the first rebuild reads every machine once")
        #expect(Self.pick(candidates) == .link("vm-0000"))

        for _ in 0..<20 { _ = Self.pick(candidates) }
        #expect(candidates.builds == 650, "unchanged passes built \(candidates.builds - 650) entries")

        // One machine starts: the pass that shows the pick wakes, and only that machine is rebuilt.
        let woke = Woke()
        withObservationTracking { _ = Self.pick(candidates) } onChange: { woke.flag.withLock { $0 = true } }
        fleet.set("vm-0420", .running)
        await Self.settle(candidates)
        #expect(woke.flag.withLock { $0 }, "the Settings pass was not woken by a machine's change")
        #expect(candidates.builds == 651, "one change rebuilt \(candidates.builds - 650) entries")
        #expect(Self.pick(candidates) == .ready("vm-0420"))
    }

    @Test func aMachineLeavingTheListLeavesThePick() async {
        let fleet = Fleet(count: 650)
        fleet.set("vm-0007", .running)
        let candidates = Self.candidates(fleet)
        #expect(candidates.pick(["user_owner"], fresh: true) {
            SettingsCloudClaudeLogin.pickMachine($0, owner: "user_owner", personal: true)
        } == .ready("vm-0007"), "a fresh pick (the sign-in's prepare) reads the machines at once")
        fleet.ids.remove("vm-0007")
        await Self.settle(candidates)
        #expect(Self.pick(candidates) == .link("vm-0000"))
        #expect(candidates.builds == 650, "removing a machine rebuilt \(candidates.builds - 650) entries")
    }

    /// In the app nothing calls `refresh`: a pass's pick schedules it on the main queue, and a change does again.
    @Test func aChangeIsRebuiltOnTheMainQueuesNextTurn() async {
        let fleet = Fleet(count: 650)
        let candidates = Self.candidates(fleet)
        _ = Self.pick(candidates)
        for _ in 0..<400 where candidates.revision == 0 { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(candidates.revision == 1, "the first pick's rebuild did not run")
        fleet.set("vm-0001", .running)
        for _ in 0..<400 where candidates.revision == 1 { try? await Task.sleep(for: .milliseconds(5)) }
        #expect(candidates.revision == 2, "a machine's change was not rebuilt")
        #expect(candidates.builds == 651)
    }
}
