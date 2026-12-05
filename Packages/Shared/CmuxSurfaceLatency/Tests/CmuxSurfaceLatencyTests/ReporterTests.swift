import CmuxSurfaceLatency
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
        #expect(rig.sink.summaryList.first?.bytes == 2_000_000)
        #expect(rig.sink.summaryList.first?.surface == .upload)
    }

    @Test("a sample that straddled the app leaving and coming back is dropped")
    func straddlingSampleIsDropped() {
        let rig = Rig()
        let token = rig.reporter.begin()
        rig.reporter.setForeground(false)
        rig.clock.advance(ms: 60_000)
        rig.reporter.setForeground(true)
        rig.reporter.finish(token, surface: .rpc, op: "daemon_ping", outcome: .ok)
        #expect(rig.sink.samples.isEmpty)
    }

    @Test("nothing starts or records while the app is in the background")
    func backgroundIsSilent() {
        let rig = Rig()
        rig.reporter.setForeground(false)
        #expect(!rig.reporter.begin().isActive)
        rig.reporter.emit(surface: .terminalEcho, op: "keystroke", nanos: 5_000_000, outcome: .ok)
        #expect(rig.sink.samples.isEmpty)
    }

    @Test("a repeated foreground state does not start a new epoch")
    func repeatedStateKeepsEpoch() {
        let rig = Rig()
        let token = rig.reporter.begin()
        rig.reporter.setForeground(true)
        rig.clock.advance(ms: 5)
        rig.reporter.finish(token, surface: .rpc, op: "daemon_ping", outcome: .ok)
        #expect(rig.sink.samples.count == 1)
    }

    @Test("a push opened from the lock screen is kept and tagged as not foreground")
    func pushOpenKeptInBackground() {
        let rig = Rig()
        rig.reporter.setForeground(false)
        let delivered = Date(timeIntervalSince1970: 1_000)
        rig.reporter.recordPushOpen(deliveredAt: delivered, now: delivered.addingTimeInterval(12.5))
        #expect(rig.sink.samples.count == 1)
        #expect(rig.sink.samples.first?.surface == .pushOpen)
        #expect(rig.sink.samples.first?.ms == 12_500)
        #expect(rig.sink.samples.first?.context.appForeground == false)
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
