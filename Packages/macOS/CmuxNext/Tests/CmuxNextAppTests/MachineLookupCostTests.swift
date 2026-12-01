@testable import CmuxNextApp
import CmuxNextAccount
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextWakeups
import Foundation
import Observation
import Testing

/// Leo, 2026-11-29: "damn weren't we migrating more shit off the main thread we'd better keep hill climbing that as
/// well as just generally finding more efficiency wins where we can fundamentally". His NIGHTLY (45a777e; his sidebar lists 649 machines)
/// spent 193 ms of every second of main-thread time in Settings' runner-link watch (`SettingsModels.watchCloudRunnerLinks`
/// re-reading `cloudUnlinkedMachines`), 744 of its 1,030 samples in `MachineRegistry.session(_:)`: a walk of every Cloud
/// machine for each listed machine, O(machines^2) a pass. The same lookup runs in the sidebar and the Settings host rows.
///
/// This measures one such pass (the watch's read, under observation tracking as the watch runs it) and one lookup of
/// every machine by id, at 65 and 650 machines. A pass must grow with the machines, not with their square.
@MainActor @Suite(.serialized)
struct MachineLookupCostTests {
    struct Cost: CustomStringConvertible {
        var machines = 0, unlinkedPassMicroseconds = 0.0, lookupPassMicroseconds = 0.0
        var description: String {
            String(format: "MACHINELOOKUP machines=%d unlinked_pass_us=%.1f lookup_pass_us=%.1f", machines, unlinkedPassMicroseconds, lookupPassMicroseconds)
        }
    }

    private struct NoLinkResolver: CloudLinkResolver {
        func open(_ key: CloudLinkKey, intent: String, origin: CloudLinkOrigin) async throws -> CloudLinkSocket {
            throw CloudLinkError.disconnected(reason: "test")
        }

        func close(_ key: CloudLinkKey) async {}
    }

    private static func microseconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1_000_000 + Double(duration.components.attoseconds) / 1_000_000_000_000
    }

    static func cost(machines: Int, rounds: Int = 40) -> Cost {
        let mainWork = MainWorkScheduler(budget: MainFrameBudget())
        let registry = MachineRegistry(local: DaemonService())
        var listed = Set<String>()
        for index in 0..<machines {
            let id = "vm-lookup-\(index)"
            listed.insert(id)
            registry.add(CloudMachineSession(machine: CloudMachine(id: id, status: .running, displayName: "VM \(index)"),
                                             appLink: CloudLinkSession(key: CloudLinkKey(machine: id), resolver: NoLinkResolver()),
                                             localIdentity: { nil }, mainWork: mainWork))
        }
        let ids = (0..<machines).map { "vm-lookup-\($0)" }
        var cost = Cost(machines: machines)
        var unlinked = 0
        var clock = ContinuousClock.now
        for _ in 0..<rounds {
            // The watch's read (PageFactory `cloudUnlinkedMachines`), as `ObservationStream` evaluates it.
            let read = withObservationTracking {
                Set(listed.filter { registry.session($0)?.daemon.liveIdentity == nil })
            } onChange: {}
            unlinked = read.count
        }
        cost.unlinkedPassMicroseconds = microseconds(.now - clock) / Double(rounds)
        #expect(unlinked == machines)
        var found = 0
        clock = .now
        for _ in 0..<rounds {
            for id in ids where registry.anyDaemon(machine: id) != nil && registry.session(id) != nil { found += 1 }
        }
        cost.lookupPassMicroseconds = microseconds(.now - clock) / Double(rounds)
        #expect(found == machines * rounds)
        return cost
    }

    /// 8x the machines costs at most 20x the time (linear is 8x; a walk per lookup made it 64x).
    @Test(.timeLimit(.minutes(2)))
    func aPassOverEveryMachineGrowsWithTheMachinesNotTheirSquare() {
        _ = Self.cost(machines: 65, rounds: 5) // warm
        let small = Self.cost(machines: 65)
        let large = Self.cost(machines: 650)
        print(small)
        print(large)
        let unlinkedRatio = large.unlinkedPassMicroseconds / max(small.unlinkedPassMicroseconds, 1)
        let lookupRatio = large.lookupPassMicroseconds / max(small.lookupPassMicroseconds, 1)
        print(String(format: "MACHINELOOKUP ratio_650_over_65 unlinked=%.1f lookup=%.1f", unlinkedRatio, lookupRatio))
        #expect(unlinkedRatio < 40, "the unlinked-machines pass grew \(unlinkedRatio)x for 10x the machines")
        #expect(lookupRatio < 40, "a lookup of every machine grew \(lookupRatio)x for 10x the machines")
    }

    /// The lookup still finds a machine added after an observer read the registry, and wakes that observer.
    @Test func anAddedMachineWakesAReaderAndIsFound() {
        let registry = MachineRegistry(local: DaemonService())
        let woke = Box()
        _ = withObservationTracking { registry.session("vm-late") } onChange: { woke.value.withLock { $0 = true } }
        let session = CloudMachineSession(machine: CloudMachine(id: "vm-late", status: .running, displayName: "Late"),
                                          appLink: CloudLinkSession(key: CloudLinkKey(machine: "vm-late"), resolver: NoLinkResolver()),
                                          localIdentity: { nil }, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
        registry.add(session)
        #expect(woke.value.withLock { $0 })
        #expect(registry.session("vm-late") === session)
        #expect(registry.remove("vm-late") === session)
        #expect(registry.session("vm-late") == nil)
    }

    private nonisolated final class Box: Sendable { let value = Mutex(false) }
}
