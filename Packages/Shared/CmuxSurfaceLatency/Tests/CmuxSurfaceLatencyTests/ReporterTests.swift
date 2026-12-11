import CmuxSurfaceLatency
import CmuxTelemetryUplink
import Foundation
import Testing

@Suite("Reporter: transfers, suspension, push open")
struct ReporterTests {
    @Test("an upload records its duration and bytes under upload")
    func uploadRecords() {
        let rig = Rig()
        let token = rig.reporter.begin()
        rig.clock.advance(ms: 800)
        rig.reporter.finish(token, surface: .upload, op: "attachment", outcome: .ok, bytes: 2_000_000)
        #expect(rig.sink.samples.map(\.surface) == [.upload])
        #expect(rig.sink.samples.first?.ms == 800)
        #expect(rig.sink.windows(.upload).first?.number("bytes") == 2_000_000)
    }

    @Test("a sample carries the link's context, the network the recorder's when the link names none")
    func contextIsTheLinks() {
        let rig = Rig(context: LatencyContext(transport: .wireguard, path: .direct))
        rig.sink.recorder.network = .cellular
        let token = rig.reporter.begin()
        rig.clock.advance(ms: 5)
        rig.reporter.finish(token, surface: .rpc, op: "daemon_ping", outcome: .ok)
        let sample = rig.sink.samples.first
        #expect(sample?.context.transport == .wireguard)
        #expect(sample?.context.path == .direct)
        #expect(sample?.context.network == .cellular)
    }

    @Test("a sample that straddled the app leaving and coming back is dropped")
    func straddlingSampleIsDropped() {
        let rig = Rig()
        let token = rig.reporter.begin()
        rig.goBackground()
        rig.clock.advance(ms: 60_000)
        rig.comeToFront()
        rig.reporter.finish(token, surface: .rpc, op: "daemon_ping", outcome: .ok)
        #expect(rig.sink.samples.isEmpty)
        #expect(rig.sink.recorder.droppedSuspendedCount == 1)
    }

    @Test("a sample measured wholly in the background is kept apart from the foreground's")
    func backgroundIsTaggedNotMixed() {
        let rig = Rig()
        rig.goBackground()
        rig.reporter.emit(surface: .terminalEcho, op: "keystroke", nanos: 5_000_000, outcome: .ok)
        #expect(rig.sink.samples.count == 1)
        #expect(rig.sink.samples.first?.appForeground == false)
    }

    @Test("a repeated foreground state does not drop a sample")
    func repeatedStateKeepsSamples() {
        let rig = Rig()
        let token = rig.reporter.begin()
        rig.comeToFront()
        rig.clock.advance(ms: 5)
        rig.reporter.finish(token, surface: .rpc, op: "daemon_ping", outcome: .ok)
        #expect(rig.sink.samples.count == 1)
        #expect(rig.sink.samples.first?.appForeground == true)
    }

    @Test("a push opened from the lock screen is kept and tagged as not foreground")
    func pushOpenKeptInBackground() {
        let rig = Rig()
        rig.goBackground()
        let delivered = Date(timeIntervalSince1970: 1_000)
        rig.reporter.recordPushOpen(deliveredAt: delivered, now: delivered.addingTimeInterval(12.5))
        #expect(rig.sink.samples.count == 1)
        #expect(rig.sink.samples.first?.surface == .pushOpen)
        #expect(rig.sink.samples.first?.ms == 12_500)
        #expect(rig.sink.samples.first?.appForeground == false)
    }

    @Test("a push opened after the app was suspended is kept, tagged with the state it opened in")
    func pushOpenAcrossSuspension() {
        let rig = Rig()
        rig.goBackground()
        rig.clock.advance(ms: 20_000)
        rig.comeToFront()
        let delivered = Date(timeIntervalSince1970: 1_000)
        rig.reporter.recordPushOpen(deliveredAt: delivered, now: delivered.addingTimeInterval(20))
        #expect(rig.sink.samples.count == 1)
        #expect(rig.sink.samples.first?.appForeground == true)
        #expect(rig.sink.recorder.droppedSuspendedCount == 0)
    }

    @Test("a push gap that is negative or over an hour is not a latency")
    func pushOpenBounds() {
        let rig = Rig()
        let delivered = Date(timeIntervalSince1970: 1_000)
        rig.reporter.recordPushOpen(deliveredAt: delivered, now: delivered.addingTimeInterval(-3))
        rig.reporter.recordPushOpen(deliveredAt: delivered, now: delivered.addingTimeInterval(3_601))
        #expect(rig.sink.samples.isEmpty)
    }
}
