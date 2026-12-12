import CmuxSurfaceLatency
import Foundation
import Testing

@Suite("RPC latency")
struct RPCLatencyTests {
    @Test("a known method gets its own op, the rest is other")
    func knownAndUnknown() {
        #expect(RPCCatalog.op(channel: .daemon, method: "attach-surface") == "daemon_attach_surface")
        #expect(RPCCatalog.op(channel: .acpmux, method: "_acpmux/sessions") == "acpmux_sessions")
        #expect(RPCCatalog.op(channel: .daemon, method: "a-method-from-the-future") == "other")
        #expect(RPCCatalog.op(channel: .acpmux, method: "_acpmux/some/path/with/args?x=1") == "other")
        // The same name on the other channel is not borrowed.
        #expect(RPCCatalog.op(channel: .acpmux, method: "attach-surface") == "other")
    }

    @Test("a prompt is a turn, not a request: it is not timed")
    func promptIsUntimed() {
        #expect(RPCCatalog.op(channel: .acpmux, method: "session/prompt") == nil)
    }

    @Test("every op is a safe code and the set is bounded")
    func opsAreSafeCodes() {
        for op in RPCCatalog.allOps {
            #expect((1...40).contains(op.utf8.count), "\(op)")
            #expect(op.utf8.allSatisfy { ($0 >= 0x61 && $0 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F }, "\(op)")
        }
        #expect(RPCCatalog.allOps.count <= 64)
    }

    @Test("a reply records rpc, its op, the round trip and ok")
    func replyRecords() {
        let rig = Rig()
        var ledger = RPCLedger<String>()
        ledger.begin("m1", op: "daemon_list_workspaces", reporter: rig.reporter)
        rig.clock.advance(ms: 42)
        ledger.end("m1", outcome: .ok, reporter: rig.reporter)
        #expect(rig.sink.samples == [.init(surface: .rpc, op: "daemon_list_workspaces", ms: 42, outcome: .ok,
                                           context: LatencyContext(transport: .webrtc, path: .turn, network: .wifi),
                                           appForeground: true)])
        #expect(ledger.count == 0)
    }

    @Test("failure and timeout are told apart, and each request is recorded once")
    func outcomes() {
        let rig = Rig()
        var ledger = RPCLedger<Int>()
        ledger.begin(1, op: "acpmux_info", reporter: rig.reporter)
        ledger.begin(2, op: "acpmux_events", reporter: rig.reporter)
        rig.clock.advance(ms: 30_000)
        ledger.end(1, outcome: .timeout, reporter: rig.reporter)
        ledger.end(2, outcome: .fail, reporter: rig.reporter)
        ledger.end(2, outcome: .fail, reporter: rig.reporter)
        // Ordered by op: events failed, info timed out. A duration is kept only for an ok sample.
        #expect(rig.sink.samples.map(\.outcome) == [.fail, .timeout])
        #expect(rig.sink.samples.map(\.op) == ["acpmux_events", "acpmux_info"])
    }

    @Test("a cancelled request records nothing")
    func dropRecordsNothing() {
        let rig = Rig()
        var ledger = RPCLedger<String>()
        ledger.begin("m1", op: "daemon_ping", reporter: rig.reporter)
        ledger.drop("m1")
        ledger.end("m1", outcome: .ok, reporter: rig.reporter)
        #expect(rig.sink.samples.isEmpty)
    }

    @Test("a channel that ends records every waiting request as a failure")
    func endAll() {
        let rig = Rig()
        var ledger = RPCLedger<String>()
        ledger.begin("m1", op: "daemon_read_screen", reporter: rig.reporter)
        ledger.begin("m2", op: "daemon_split", reporter: rig.reporter)
        rig.clock.advance(ms: 10)
        ledger.endAll(outcome: .fail, reporter: rig.reporter)
        #expect(rig.sink.samples.count == 2)
        #expect(rig.sink.samples.allSatisfy { $0.outcome == .fail })
    }

    @Test("a method that is not timed starts nothing")
    func nilOpStartsNothing() {
        let rig = Rig()
        var ledger = RPCLedger<String>()
        ledger.begin("m1", op: nil, reporter: rig.reporter)
        #expect(ledger.count == 0)
    }

    @Test("a per-keystroke op is timed one call in eight")
    func sampledOp() {
        let rig = Rig()
        var ledger = RPCLedger<Int>()
        for id in 1...32 {
            ledger.begin(id, op: "daemon_send", reporter: rig.reporter)
            rig.clock.advance(ms: 1)
            ledger.end(id, outcome: .ok, reporter: rig.reporter)
        }
        #expect(rig.sink.samples.count == 4)
    }

    @Test("a request begun in the foreground is tracked until it ends")
    func trackedUntilEnd() {
        let rig = Rig()
        var ledger = RPCLedger<String>()
        ledger.begin("m1", op: "daemon_ping", reporter: rig.reporter)
        #expect(ledger.count == 1)
        ledger.end("m1", outcome: .ok, reporter: rig.reporter)
        #expect(ledger.count == 0)
    }
}
