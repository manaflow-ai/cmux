// The coordinator is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Workspaces' pull to refresh with one, two and three linked Macs, one of them slow or never answering
/// (`LiveCoordinator.refreshWorkspaces`). Every Mac lists at once and each Mac's rows show as its list
/// answers; the pull waits for a Mac at most its bound, and a Mac's list already out is joined, not
/// asked again. Before, the Macs listed one after another: a Mac whose list never came back held every
/// Mac after it, and the pull, for its list's whole 15 s deadline (Aziz's iPhone, 2026-12-05: the wheel
/// "gets stuck on spinning every time", and the read behind it took tens of seconds).
///
/// A fast Mac answers its list 100 ms after it is asked, a slow one 1.5 s after; one that never answers
/// holds it past the test. Each pull's Macs hold one more workspace, "<Mac> pulled", from the pull on.
///
/// Every case times the pull on the wall clock against the coordinator's real 2 s wait, so the suite runs only in a
/// run of its own (`CMUX_KIT_MEASURED_ALONE=1`: each simulator run of the kit runs it after the rest, through
/// scripts/ci/ios_kit_measured_alone.py). Beside the other `@MainActor` suites of CmuxMobileLiveTests the pull
/// returned 3251 ms in, past its 3 s bound, in a whole-kit run (T54). No bound changes.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(6)),
       .enabled(if: ProcessInfo.processInfo.environment["CMUX_KIT_MEASURED_ALONE"] == "1",
                "times the pull on the wall clock: runs alone, CMUX_KIT_MEASURED_ALONE=1"))
struct WorkspacesPullTests {
    let host = "svc-\(UUID().uuidString.prefix(8).lowercased()).cmuxMobile.test"
    static let fast: Duration = .milliseconds(100)
    static let slow: Duration = .milliseconds(1500)
    /// The pull's bound per Mac (`LiveCoordinator.workspacesPullWait`, 2 s), with room for a busy runner.
    static let pullBound: Duration = .milliseconds(3000)
    /// The fast Macs' own time, with room for a busy runner.
    static let fastBound: Duration = .milliseconds(1000)

    enum Slow: String { case slow, never }

    /// When each Mac's pulled rows showed, when the pull returned, from the pull's start; and the lists asked.
    struct Timing {
        var rows: [String: Duration] = [:]
        var returned: Duration?
        var lists = 0
    }

    @MainActor
    final class Clocked {
        var returned: Duration?
    }

    /// The pulls that returned.
    @MainActor
    final class Returned {
        var count = 0
    }

    /// A coordinator linked to `macs` (all shown, as the Workspaces list shows them), each Mac's bind
    /// lists answered, the rows live.
    private func linked(_ macs: [String], dialer: PacedListDialer) async -> (LiveCoordinator, AppStore, String) {
        let teamID = "t-pull-\(UUID().uuidString.prefix(8))"
        let userID = "user-\(UUID().uuidString)"
        let directory = FileManager.default.temporaryDirectory.appending(path: "cmux-mobile-pull-\(UUID().uuidString)")
        let snapshots = LiveSnapshotStore(directory: directory)
        let saved = Date(timeIntervalSince1970: 1_000)
        snapshots.save(LiveSnapshot(
            teamID: teamID, teamName: "Pull",
            macs: macs.map { MacDevice(id: $0, name: $0.uppercased(), isOnline: true) },
            linkedMacID: macs[0],
            workspaces: Dictionary(uniqueKeysWithValues: macs.map { ($0, LiveSnapshot.MacWorkspaces(workspaces: [], savedAt: saved)) })
        ), accountID: userID)
        snapshots.flush()
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let live = LiveCoordinator(
            store: store,
            api: LiveAPI(baseURL: URL(string: "https://\(host)")!, session: ServiceStub.session()) { _ in "token" },
            identity: DeviceIdentity(link: UUID().uuidString, presence: UUID().uuidString),
            userID: userID, deviceName: "iPhone", transport: .wireGuard, dialer: dialer,
            feedStore: FeedStore(items: []), snapshots: snapshots
        )
        live.showing(macIDs: nil)
        await until {
            macs.allSatisfy { mac in
                store.macDataPhase(mac) == .live && dialer.pace.answers(mac) >= 2 && live.sessions[mac]?.workspaces.isBound == true
            }
        }
        for mac in macs { await live.sessions[mac]?.workspaces.waitForUpdates() }
        return (live, store, "cmuxMobile.live.mac.\(teamID)")
    }

    private func until(_ done: () -> Bool) async {
        // No deadline of its own: the suite's time limit bounds a hang (cmux#40635).
        while !done(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) } // test: polls the condition
    }

    private func pulled(_ store: AppStore, _ mac: String) -> Bool {
        store.workspaces.contains { $0.macID == mac && $0.title == "\(mac) pulled" }
    }

    /// The Macs' blocks in the store's order, each named once per block.
    private func macBlocks(_ store: AppStore) -> [String] {
        store.workspaces.map(\.macID).reduce(into: []) { blocks, mac in if blocks.last != mac { blocks.append(mac) } }
    }

    /// One pull: `slowMac` lists at `kind`'s pace, every other Mac at ``fast``. Waits for the pull to return
    /// and for every Mac that answers to show its pulled rows (at most 20 s).
    private func pull(_ live: LiveCoordinator, _ store: AppStore, dialer: PacedListDialer, macs: [String],
                      slowMac: String?, kind: Slow) async -> Timing {
        let pace = dialer.pace
        for mac in macs {
            pace.pull(mac)
            let paced: ListPace.Pace
            if mac != slowMac { paced = .after(Self.fast) } else { paced = kind == .slow ? .after(Self.slow) : .never }
            pace.set(paced, for: mac)
        }
        let asked = macs.reduce(0) { $0 + pace.lists($1) }
        let clock = ContinuousClock()
        let start = clock.now
        let pulling = Clocked()
        Task {
            await live.refreshWorkspaces()
            pulling.returned = clock.now - start
        }
        var timing = Timing()
        let answering = macs.filter { !($0 == slowMac && kind == .never) }
        while (pulling.returned == nil || timing.rows.count < answering.count), clock.now - start < .seconds(20) {
            for mac in macs where timing.rows[mac] == nil && pulled(store, mac) { timing.rows[mac] = clock.now - start }
            try? await Task.sleep(for: .milliseconds(1)) // test: samples the store each millisecond
        }
        timing.returned = pulling.returned
        timing.lists = macs.reduce(0) { $0 + pace.lists($1) } - asked
        return timing
    }

    private static func ms(_ duration: Duration?) -> String {
        guard let duration else { return "-" }
        return String(Int((duration / .milliseconds(1)).rounded()))
    }

    /// Three Macs, one never answering its list: the other two's pulled rows show in their own time, and
    /// the pull returns within its bound. Run with the silent Mac in each place (the coordinator holds its
    /// Macs in a dictionary, so a Mac's place in a one-after-another read was luck).
    @Test func threeMacsOneNeverAnswersTheOtherTwoShowInTheirOwnTime() async {
        let macs = ["m1", "m2", "m3"]
        for silent in macs {
            let dialer = PacedListDialer()
            let (live, store, key) = await linked(macs, dialer: dialer)
            let timing = await pull(live, store, dialer: dialer, macs: macs, slowMac: silent, kind: .never)
            for mac in macs where mac != silent {
                let shown = timing.rows[mac]
                #expect(shown != nil && shown! < Self.fastBound,
                        "\(mac)'s rows showed \(Self.ms(shown)) ms into the pull, with \(silent) never answering")
            }
            #expect(timing.rows[silent] == nil)
            #expect(timing.returned != nil && timing.returned! < Self.pullBound,
                    "the pull returned \(Self.ms(timing.returned)) ms in, waiting on \(silent)")
            live.stop()
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// One Mac, its list never answering: the pull returns at its bound, not at the list's deadline.
    @Test func thePullWaitsForAMacAtMostItsBound() async {
        let dialer = PacedListDialer()
        let (live, store, key) = await linked(["m1"], dialer: dialer)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let timing = await pull(live, store, dialer: dialer, macs: ["m1"], slowMac: "m1", kind: .never)
        #expect(timing.returned != nil && timing.returned! < Self.pullBound, "the pull returned \(Self.ms(timing.returned)) ms in")
        #expect(timing.lists == 1)
        live.stop()
    }

    /// Ten pulls while the Mac's list is out ask for nothing more: one list answers them all. Before, the
    /// second pull marked the list to run again, so the Mac listed twice.
    @Test func repeatedPullsWhileAListIsOutAskForNoMore() async {
        let dialer = PacedListDialer()
        let (live, store, key) = await linked(["m1"], dialer: dialer)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let pace = dialer.pace
        pace.pull("m1")
        pace.set(.held, for: "m1")
        let asked = pace.lists("m1")
        Task { await live.refreshWorkspaces() }
        await until { pace.held("m1") == 1 }
        let back = Returned()
        let pulls = (0..<9).map { _ in
            Task {
                await live.refreshWorkspaces()
                back.count += 1
            }
        }
        // Every pull has reached the Mac's list before it answers: each returns at its bound (2 s) with the
        // list still held, which it can only do once it has asked. Not past 5 s: a pull that waits for the
        // list (as each did before) has asked too, and the release below ends it.
        let clock = ContinuousClock()
        let start = clock.now
        while back.count < 9, clock.now - start < .seconds(5) {
            try? await Task.sleep(for: .milliseconds(5)) // test: polls the pulls, up to 5 s
        }
        #expect(back.count == 9, "\(back.count) of nine pulls returned while the Mac held its list 5 s")
        // A list asked for after this one answers at once, so a second list shows in the count, not as a hang.
        pace.set(.now, for: "m1")
        pace.release("m1")
        for pullTask in pulls { await pullTask.value }
        await until { pulled(store, "m1") }
        for _ in 0..<25 { try? await Task.sleep(for: .milliseconds(2)) } // test: a window for a list that must not come
        #expect(pace.lists("m1") - asked == 1, "ten pulls asked the Mac for \(pace.lists("m1") - asked) lists")
        pace.release("m1", all: true)
        live.stop()
    }

    /// A Mac that refuses its list: the other Macs' pulled rows still show at once, the refusing Mac says
    /// so (its sync's error), and the pull returns without waiting for anything.
    @Test func aMacThatRefusesItsListHoldsNoOtherBack() async {
        let macs = ["m1", "m2", "m3"]
        let dialer = PacedListDialer()
        let (live, store, key) = await linked(macs, dialer: dialer)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        for mac in macs { dialer.pace.pull(mac) }
        dialer.pace.set(.fails, for: "m2")
        dialer.pace.set(.after(Self.fast), for: "m1")
        dialer.pace.set(.after(Self.fast), for: "m3")
        let clock = ContinuousClock()
        let start = clock.now
        await live.refreshWorkspaces()
        let returned = clock.now - start
        await until { pulled(store, "m1") && pulled(store, "m3") }
        #expect(returned < Self.fastBound, "the pull returned \(Self.ms(returned)) ms in")
        #expect(!pulled(store, "m2"))
        #expect(live.sessions["m2"]?.workspaces.lastError != nil, "the refusing Mac's list says nothing went wrong")
        #expect(live.sessions["m1"]?.workspaces.lastError == nil)
        live.stop()
    }

    /// The timing table (the PR's numbers): 1, 2 and 3 Macs, one slow (1.5 s) or never answering, in each
    /// place. Each row: when the fast Macs' rows showed (the latest of them), when the slow Mac's did, when
    /// the pull returned, the lists asked, and the Macs' order in the store before and after.
    @Test func pullTimingTable() async {
        var lines: [String] = []
        for count in 1...3 {
            let macs = (1...count).map { "m\($0)" }
            for kind in [Slow.slow, .never] {
                for slowMac in macs {
                    let dialer = PacedListDialer()
                    let (live, store, key) = await linked(macs, dialer: dialer)
                    let before = macBlocks(store)
                    let timing = await pull(live, store, dialer: dialer, macs: macs, slowMac: slowMac, kind: kind)
                    let after = macBlocks(store)
                    let fastest = macs.filter { $0 != slowMac }.compactMap { timing.rows[$0] }.max()
                    let line = "PULL-TIMING macs=\(count) slow=\(kind.rawValue) slow_mac=\(slowMac) "
                        + "fast_rows_ms=\(count == 1 ? "-" : Self.ms(fastest)) slow_rows_ms=\(Self.ms(timing.rows[slowMac])) "
                        + "pull_returned_ms=\(Self.ms(timing.returned)) lists=\(timing.lists) order=\(before == after ? "kept" : "\(before)->\(after)")"
                    print(line)
                    lines.append(line)
                    if count > 1 {
                        #expect(fastest != nil && fastest! < Self.fastBound, "\(line)")
                    }
                    if kind == .slow {
                        #expect(timing.rows[slowMac] != nil, "\(line)")
                    }
                    #expect(timing.returned != nil && timing.returned! < Self.pullBound, "\(line)")
                    #expect(timing.lists == count, "\(line)")
                    #expect(before == after, "\(line)")
                    // Each Mac's rows once: no row twice after a pull.
                    let ids = store.workspaces.map { "\($0.macID)/\($0.id)" }
                    #expect(Set(ids).count == ids.count, "\(line): a row twice")
                    live.stop()
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        }
        // One record of the whole table: the run's log and its attachments (the PR's numbers).
        let table = "PULL-TIMING-TABLE\n" + lines.joined(separator: "\n")
        print(table)
        Attachment.record(table, named: "pull-timing.txt")
    }
}
#endif
