#if DEBUG
import Foundation
import Testing
@testable import CmuxMobileTransport

/// The terminal latency bench's byte reading (TerminalLatencyTrace): the probe count pairs the k-th key with the
/// k-th echoed `~`, and frame marks time a full-screen program's frames from the Mac's print to the phone's frame.
@Suite struct TerminalLatencyTraceTests {
    @Test func countsEveryProbeByteInABatch() {
        #expect(TerminalLatencyTrace.probes(Data("y\ny\n".utf8)) == 0)
        #expect(TerminalLatencyTrace.probes(Data("~".utf8)) == 1)
        // Two echoes in one batch (a flood held them): both keys are paired with it.
        #expect(TerminalLatencyTrace.probes(Data("y\n~y\n~".utf8)) == 2)
    }

    @Test func readsFrameMarksInOrder() {
        let bytes = Data("\u{1B}]7777;1796368042973\u{07}\u{1B}[HAAAA\u{1B}]7777;1796368042990\u{07}".utf8)
        #expect(TerminalLatencyTrace.frameMarks(bytes) == [1_796_368_042_973, 1_796_368_042_990])
    }

    @Test func skipsOtherOSCsAndCutMarks() {
        // Another OSC, a mark without its BEL (cut by a batch boundary) and a near miss are no marks.
        let other = Data("\u{1B}]777;notify\u{07}\u{1B}]7777;12".utf8)
        #expect(TerminalLatencyTrace.frameMarks(other).isEmpty)
        let nearMiss = Data("\u{1B}]7778;5\u{07}\u{1B}]7777;6\u{07}".utf8)
        #expect(TerminalLatencyTrace.frameMarks(nearMiss) == [6])
    }

    @Test func isOffWithoutItsLaunchArgument() {
        // A test process (and any normal launch) has no -CmuxMobileLatencyTrace: every hook is one Bool read.
        #expect(!TerminalLatencyTrace.isEnabled)
        TerminalLatencyTrace.shared.start()
        TerminalLatencyTrace.hit(.drain, data: Data("~".utf8))
        #expect(TerminalLatencyTrace.shared.stop().isEmpty)
        #expect(!TerminalLatencyTrace.shared.isWatched(ObjectIdentifier(NSObject())))
    }
}
#endif
