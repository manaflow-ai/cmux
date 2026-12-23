@testable import CmuxMetalListCore
import Foundation
import Testing

/// A bench times what reached the screen from the present log: with frames drawn on a render thread, a fold on cmux23
/// (r19) showed no new frame for 450 to 490 ms while the main thread's ticks, which the bench timed, were on time.
@Suite struct ListPresentLogTests {
    @Test func presentsAreLoggedWhileRecordingWithTheirOwnTimeOrTheCallbacks() {
        let log = ListPresentLog()
        log.presented(serial: 1, presentedTime: 10, now: 10.001)
        #expect(log.newestPresented == 1, "the newest present is kept outside a recording too")
        log.begin()
        log.presented(serial: 3, presentedTime: 0, now: 12.5)
        log.presented(serial: 2, presentedTime: 12.4, now: 12.6)
        log.gpu(ms: 0.4)
        log.renderCpu(ms: 1.2)
        #expect(log.newestPresented == 3, "a present arriving late does not make an older frame the newest")
        let taken = log.end()
        #expect(taken.presents == [.init(serial: 3, time: 12.5, reported: false), .init(serial: 2, time: 12.4, reported: true)])
        #expect(taken.gpuMs == [0.4])
        #expect(taken.renderCpuMs == [1.2])
        log.presented(serial: 4, presentedTime: 13, now: 13)
        log.gpu(ms: 1)
        log.begin()
        #expect(log.end() == ListPresentLog.Taken(), "nothing is logged between recordings")
    }

    @Test func threadAndProcessCPUAdvanceWithWork() {
        let thread = ListPresentLog.threadCPUNanos() ?? 0, process = ListPresentLog.processCPUNanos()
        var x = 0.0
        for i in 0..<2_000_000 { x += sin(Double(i)) }
        #expect(x.isFinite)
        #expect((ListPresentLog.threadCPUNanos() ?? 0) > thread)
        #expect(ListPresentLog.processCPUNanos() > process)
    }
}
