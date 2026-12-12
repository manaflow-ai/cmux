#if os(iOS) && DEBUG
import Foundation
import Testing
@testable import CmuxMobileChief

/// The bench says what the machine under it did to the app (`ChiefBenchHostLoad`): a frame that
/// waited for a core, or ran on efficiency cores, read long on a shared simulator host for no
/// work of the app's (2026-12-10: the same commit's status-bar tap, 12 ms in its longest frame
/// on a quiet host and 66 ms on a busy one). And each late frame says where the main thread
/// was (`ChiefBenchPhase.LateFrame.stacks`).
@Suite @MainActor struct ChiefBenchHostLoadTests {
    typealias Reading = ChiefBenchHostLoad.Reading

    @Test func theWaitIsTheRunnableTimeThatWasNotCPUTime() {
        let span = ChiefBenchHostLoad.span(from: Reading(runnable: 1.000, cpu: 0.500, performance: 0.500),
                                           to: Reading(runnable: 1.030, cpu: 0.520, performance: 0.520))
        #expect(abs(span.waitingMs - 10) < 0.001, "30 ms runnable, 20 of them on a core")
        #expect(span.performanceShare == 1)
        #expect(span.isBusy(), "ten milliseconds with no core")
    }

    @Test func workOnEfficiencyCoresIsABusyHost() {
        let span = ChiefBenchHostLoad.span(from: Reading(runnable: 2, cpu: 1, performance: 0.9),
                                           to: Reading(runnable: 2.020, cpu: 1.020, performance: 0.905))
        #expect(abs(span.waitingMs) < 0.001)
        #expect(abs((span.performanceShare ?? 0) - 0.25) < 0.001)
        #expect(span.isBusy())
    }

    @Test func aQuietHostIsNotBusy() {
        let span = ChiefBenchHostLoad.span(from: Reading(runnable: 2, cpu: 1, performance: 0.9),
                                           to: Reading(runnable: 2.0125, cpu: 1.012, performance: 0.912))
        #expect(abs(span.waitingMs - 0.5) < 0.001)
        #expect(span.performanceShare == 1)
        #expect(!span.isBusy())
    }

    /// Too little CPU time to say where it ran, and a machine that reports no performance-core
    /// time at all: no share, and the wait alone decides.
    @Test func noShareWithoutEnoughToGoOn() {
        let idle = ChiefBenchHostLoad.span(from: Reading(runnable: 2, cpu: 1, performance: 0.9),
                                           to: Reading(runnable: 2.0002, cpu: 1.0002, performance: 0.9))
        #expect(idle.performanceShare == nil && !idle.isBusy())
        let noFigure = ChiefBenchHostLoad.span(from: Reading(runnable: 2, cpu: 1, performance: 0),
                                               to: Reading(runnable: 2.02, cpu: 1.02, performance: 0))
        #expect(noFigure.performanceShare == nil && !noFigure.isBusy())
    }

    /// The kernel's figures for this process exist on a simulator, where the bench is judged,
    /// and only grow.
    @Test func thisProcessHasFigures() throws {
        #if targetEnvironment(simulator)
        let first = try #require(ChiefBenchHostLoad.read())
        #else
        guard let first = ChiefBenchHostLoad.read() else { return }
        #endif
        var sum = 0.0
        for index in 0..<200_000 { sum += Double(index).squareRoot() }
        #expect(sum > 0)
        let second = try #require(ChiefBenchHostLoad.read())
        #expect(second.cpu > first.cpu && second.runnable >= first.runnable && second.performance >= first.performance)
        #expect(second.runnable > 0)
    }

    @Test func aTraceLineCarriesTheHostsFigures() {
        #expect(ChiefBenchRecorder.traceHost(nil) == #""wait":null,"p":null"#)
        #expect(ChiefBenchRecorder.traceHost(.init(waitingMs: 3.456, performanceShare: 0.5)) == #""wait":3.46,"p":0.50"#)
        #expect(ChiefBenchRecorder.traceHost(.init(waitingMs: 0, performanceShare: nil)) == #""wait":0.00,"p":null"#)
    }

    @Test func aLateFramesStacksAreCutShort() {
        let long = String(repeating: "x", count: 200)
        #expect(ChiefBenchRecorder.shortStack("main;\(long);leaf 7", limit: 10) == "main;xxxxxxxxxx…;leaf 7")
        #expect(ChiefBenchRecorder.shortStack("main;leaf 12") == "main;leaf 12")
        #expect(ChiefBenchRecorder.shortStack("nocount") == "nocount")
    }

    /// Only the innermost frames of each stack, and only the most sampled stacks: samples are a
    /// count, then that many addresses, innermost first.
    @Test func foldedStacksCanKeepTheInnermostFramesOnly() {
        // Addresses with no symbol fold to "?": three samples of one five-deep stack.
        let one: [UInt] = [5, 1, 2, 3, 4, 5]
        let samples = one + one + one
        let all = ChiefBenchStackSampler.folded(samples)
        #expect(all == "?;?;?;?;? 3")
        #expect(ChiefBenchStackSampler.folded(samples, innermost: 2) == "?;? 3")
        #expect(ChiefBenchStackSampler.folded(samples, innermost: 9) == all)
        #expect(ChiefBenchStackSampler.folded(samples, innermost: 2, top: 0).isEmpty)
        #expect(ChiefBenchStackSampler.folded([]).isEmpty)
    }

    /// The functions most often on the stack: each counted once a sample, however often it is on
    /// that sample's stack, and the frames under all main-thread work left out.
    @Test func theFunctionsMostOftenOnTheStackAreCountedOnceASample() {
        // Addresses with no symbol are all "?": three samples, each five deep.
        let one: [UInt] = [5, 1, 2, 3, 4, 5]
        let found = ChiefBenchStackSampler.inclusive(one + one + one, top: 4)
        #expect(found.count == 1)
        #expect(found.first?.name == "?")
        #expect(found.first?.samples == 3)
        #expect(ChiefBenchStackSampler.inclusive(one, top: 0).isEmpty)
        #expect(ChiefBenchStackSampler.inclusive([], top: 4).isEmpty)
        #expect(ChiefBenchStackSampler.isPlumbing("__CFRunLoopDoSource1 (CoreFoundation)"))
        #expect(ChiefBenchStackSampler.isPlumbing("_ZN2UC10DriverCore18continueProcessingEv (UpdateCycle)"))
        #expect(!ChiefBenchStackSampler.isPlumbing("CmuxConversationUI.MessageCell.configure(model:) (CmuxMobileApp)"))
        #expect(!ChiefBenchStackSampler.isPlumbing("-[UICollectionView layoutSubviews] (UIKitCore)"))
    }

    @Test func aLongFunctionNameIsCutAndKeepsItsImage() {
        #expect(ChiefBenchRecorder.shortName("short (UIKitCore)") == "short (UIKitCore)")
        let long = String(repeating: "a", count: 120) + " (CmuxMobileApp)"
        let cut = ChiefBenchRecorder.shortName(long)
        #expect(cut.hasPrefix(String(repeating: "a", count: 96) + "…"))
        #expect(cut.hasSuffix("(CmuxMobileApp)"))
    }

    /// A phase's result carries its late frames, and reads back.
    @Test func aLateFrameRoundTripsInAResult() throws {
        var phase = ChiefBenchPhase(name: "deep-older", still: false)
        phase.hostWaitMsPerSecond = 12.5
        phase.lateFrames = [.init(t: 1.25, ms: 21.4, intervalMs: 66.4, response: false, hostWaitMs: 9.1, hostPerformanceShare: 0.4, stacks: ["a;b 3"])]
        let back = try JSONDecoder().decode(ChiefBenchPhase.self, from: JSONEncoder().encode(phase))
        #expect(back.lateFrames == phase.lateFrames && back.hostWaitMsPerSecond == 12.5 && back.hostPerformanceShare == nil)
    }
}
#endif
