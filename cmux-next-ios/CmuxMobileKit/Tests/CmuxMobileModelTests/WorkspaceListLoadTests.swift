import Foundation
import Testing
@testable import CmuxMobileModel

@Suite struct WorkspaceListLoadTests {
    /// A recorder whose origin is fixed and whose clock stands still: "now" is `start`, for the
    /// recorder's `elapsed` and its instants alike, so the time the test takes to run is in no phase.
    private final class Origin: @unchecked Sendable {
        let start = ContinuousClock.now
        var ms: Double { 0 }
    }

    private func recorder(_ origin: Origin, network: String? = "cellular") -> WorkspaceListLoadRecorder {
        WorkspaceListLoadRecorder(elapsed: { ("launch", origin.ms) }, network: { network }, now: { origin.start })
    }

    @Test func aLoadRecordsItsPhasesInOrder() {
        let origin = Origin()
        let t0 = origin.start
        let loads = recorder(origin)
        loads.noteLink(macID: "m", path: "turn", transport: "wireguard",
                       dialSteps: [("wg_handshake", 420), ("turn_allocate", 300)], at: t0 + .milliseconds(900))
        loads.begin(macID: "m", at: t0 + .milliseconds(1_000))
        loads.request(macID: "m", cmd: "setup", sent: t0 + .milliseconds(1_000), firstByte: t0 + .milliseconds(1_300),
                      lastByte: t0 + .milliseconds(1_400), wireBytes: 20_000, bytes: 70_000)
        for page in 0..<3 {
            let sent = t0 + .milliseconds(1_400 + page * 400)
            loads.request(macID: "m", cmd: "list-workspaces", sent: sent, firstByte: sent + .milliseconds(300),
                          lastByte: sent + .milliseconds(400), wireBytes: 18_000, bytes: 65_000)
        }
        loads.capabilities(macID: "m", ["list-workspaces-slim-v1", "page-tabs-v1", "list-workspaces-omit-empty-v1"])
        loads.mark(macID: "m", .applyStart, at: t0 + .milliseconds(2_600))
        loads.mark(macID: "m", .applyEnd, at: t0 + .milliseconds(2_700))
        loads.mark(macID: "m", .live, at: t0 + .milliseconds(2_700))
        loads.request(macID: "m", cmd: "list-personal", sent: t0 + .milliseconds(2_700), firstByte: nil,
                      lastByte: t0 + .milliseconds(3_200), wireBytes: 5_000, bytes: 5_000)
        loads.finish(macID: "m", outcome: .complete, rows: 2_500, at: t0 + .milliseconds(3_200))

        let load = try! #require(loads.loads().last)
        #expect(load.kind == .cold)
        #expect(load.network == "cellular")
        #expect(load.path == "turn")
        #expect(load.handshakeMs == 420)
        #expect(load.pageCount == 4)
        #expect(load.rows == 2_500)
        #expect(load.outcome == .complete)
        // Compressed replies imply deflate; the Mac's words give the rest, in a fixed order.
        #expect(load.capabilities == [.deflate, .omitEmpty, .slim])
        #expect(load.phases.map(\.name) == ["connect", "channel", "setup", "pages", "apply", "reads"])
        #expect(abs((load.linkUpMs ?? 0) - 900) < 5)
        // Three pages read one after another: three round trips of waiting, plus the setup's.
        #expect(abs(load.pageWaitMs - 1_200) < 5)
        #expect(load.biggestPhase?.name == "pages")
    }

    @Test func updatingClearedEndsTheLatestFinishedLoad() {
        let origin = Origin()
        let loads = recorder(origin)
        loads.begin(macID: "m")
        loads.finish(macID: "m", outcome: .complete)
        loads.updatingCleared()
        let load = try! #require(loads.loads().last)
        #expect(load.updatingClearedMs != nil)
        #expect(load.phases.last?.name == "updating")
        // A second clear does not move it.
        let first = load.updatingClearedMs
        loads.updatingCleared()
        #expect(loads.loads().last?.updatingClearedMs == first)
    }

    @Test func aSecondLoadOfTheSameMacIsAReconnectAndEndsTheFirstAsPartial() {
        let origin = Origin()
        let loads = recorder(origin)
        loads.begin(macID: "m")
        loads.begin(macID: "m")
        loads.finish(macID: "m", outcome: .complete)
        let all = loads.loads()
        #expect(all.map(\.outcome) == [.partial, .complete])
        #expect(all.map(\.kind) == [.cold, .reconnect])
    }

    @Test func observersHearEachEndAndTheLaterClear() {
        let origin = Origin()
        let loads = recorder(origin)
        final class Box: @unchecked Sendable { var seen: [WorkspaceListLoad] = [] }
        let box = Box()
        loads.addObserver { box.seen.append($0) }
        loads.begin(macID: "m")
        loads.finish(macID: "m", outcome: .complete)
        loads.updatingCleared()
        #expect(box.seen.count == 2)
        #expect(box.seen[0].id == box.seen[1].id)
        #expect(box.seen[1].updatingClearedMs != nil)
    }

    @Test func historyKeepsAtMostAFewLoadsAMac() {
        let loads = recorder(Origin())
        for _ in 0..<(WorkspaceListLoadRecorder.historyPerMac + 5) {
            loads.begin(macID: "m")
            loads.finish(macID: "m", outcome: .complete)
        }
        #expect(loads.loads().count == WorkspaceListLoadRecorder.historyPerMac)
    }

    @Test func aStaleLinkIsNotThisLoadsConnect() {
        let origin = Origin()
        let loads = recorder(origin)
        let now = origin.start
        loads.noteLink(macID: "m", path: "direct", transport: "wireguard", at: now - .seconds(600))
        loads.begin(macID: "m", at: now)
        loads.finish(macID: "m", outcome: .complete)
        let load = try! #require(loads.loads().last)
        #expect(load.linkUpMs == nil)
        #expect(load.path == "direct")
    }

    @Test func theLoadEncodesForTheDashboard() throws {
        var load = WorkspaceListLoad(macID: "m", kind: .cold, attempt: "launch")
        load.requests = [.init(cmd: "setup", sentMs: 0, firstByteMs: 10, lastByteMs: 20, wireBytes: 1, bytes: 2)]
        load.capabilities = [.slim]
        let data = try JSONEncoder().encode(load)
        let back = try JSONDecoder().decode(WorkspaceListLoad.self, from: data)
        #expect(back == load)
    }

    /// `begin` reads "now" once, before it reads the origin's elapsed time, and measures both against
    /// that one instant: time spent between the two reads (a slow `elapsed`, a preempted thread, a
    /// loaded CI machine) moves no phase. Before, it read the instant again after `elapsed`, so the
    /// channel opened that much earlier than it did. Uses only the recorder's real clock, so it
    /// compiles against the recorder before and after the injected clock.
    @Test func timeSpentReadingTheOriginMovesNoPhase() {
        let start = ContinuousClock.now - .seconds(1)
        final class Read: @unchecked Sendable { var ms: Double = -1 }
        let read = Read()
        let loads = WorkspaceListLoadRecorder(elapsed: {
            read.ms = WorkspaceListLoadRecorder.ms(ContinuousClock.now - start)
            Thread.sleep(forTimeInterval: 0.25)
            return ("launch", read.ms)
        }, network: { "cellular" })
        loads.begin(macID: "m")
        loads.finish(macID: "m", outcome: .complete, at: start + .seconds(5))

        let load = try! #require(loads.loads().last)
        // The channel opened at the elapsed time the origin read, not 250 ms before it.
        #expect(load.channelOpenMs == read.ms)
    }
}
