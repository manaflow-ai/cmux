import AppKit
import CmuxNextCompat
@testable import CmuxNextTerminal
import CmuxNextWakeups
import Foundation
import GhosttyNextKit
import Testing

/// Verifies and benchmarks the lock-free `TerminalLinkPointer.ViewportMoveGate` that prevents
/// high-throughput 120 Hz terminal output (Kitty Graphics frames, TUIs, rapid scroll) from
/// scheduling redundant `MainActor` link-hover wakeups on every PTY chunk.
@MainActor @Suite(.serialized)
struct TerminalOutputThroughput120HzBenchTests {
    @Test func viewportMoveGateSkipsAllDispatchesWhenIdleAndCoalescesBurstsWhenActive() {
        let gate = TerminalLinkPointer.ViewportMoveGate()
        #expect(!gate.isActive)

        // 2,400 PTY output chunks while no wrapped link is hovered: zero dispatches claimed.
        for _ in 0..<2_400 {
            #expect(!gate.claimDispatch())
        }
        #expect(gate.scheduledDispatches == 0)

        // Hovering a wrapped link activates the gate; a 200-chunk burst coalesces to 1 wakeup.
        gate.setActive(true)
        #expect(gate.isActive)
        var claimed = 0
        for _ in 0..<200 where gate.claimDispatch() {
            claimed += 1
        }
        #expect(claimed == 1)
        #expect(gate.scheduledDispatches == 1)

        // Completing the main-actor pass re-arms the slot so follow-up output is never missed.
        gate.finishDispatch()
        #expect(gate.claimDispatch())
        #expect(gate.scheduledDispatches == 2)

        // Clearing the wrapped link immediately stops future dispatches.
        gate.finishDispatch()
        gate.setActive(false)
        #expect(!gate.claimDispatch())
        #expect(gate.scheduledDispatches == 2)
    }

    @Test func highThroughput120HzOutputWakeupOverheadBenchmark() async {
        // 2 seconds of 120 Hz Kitty Graphics / high-throughput TUI output (~10 PTY chunks per frame = 2,400 chunks).
        let chunks = 2_400
        let queue = DispatchQueue(label: "test.terminal.output.bench", qos: .userInteractive)
        let gate = TerminalLinkPointer.ViewportMoveGate()
        let beforeDispatches = Atomic<Int>(0)
        let afterDispatches = Atomic<Int>(0)

        let beforeElapsedMs: Double = await withCheckedContinuation { continuation in
            queue.async {
                let clock = ContinuousClock()
                let elapsed = clock.measure {
                    for _ in 0..<chunks {
                        MainDelivery().later {
                            beforeDispatches.add(1, ordering: .relaxed)
                        }
                    }
                }
                let ms = Self.millis(elapsed)
                MainDelivery().later {
                    continuation.resume(returning: ms)
                }
            }
        }

        let afterElapsedMs: Double = await withCheckedContinuation { continuation in
            queue.async {
                let clock = ContinuousClock()
                let elapsed = clock.measure {
                    for _ in 0..<chunks {
                        guard gate.claimDispatch() else { continue }
                        MainDelivery().later {
                            afterDispatches.add(1, ordering: .relaxed)
                            gate.finishDispatch()
                        }
                    }
                }
                continuation.resume(returning: Self.millis(elapsed))
            }
        }

        let speedup = beforeElapsedMs / max(afterElapsedMs, 0.0001)
        print(
            "BENCH-120HZ terminal_output_link_wakeups chunks=\(chunks) "
                + "before_main_dispatches=\(beforeDispatches.load(ordering: .relaxed)) "
                + "after_main_dispatches=\(afterDispatches.load(ordering: .relaxed)) "
                + "before_lane_ms=\(String(format: "%.3f", beforeElapsedMs)) "
                + "after_lane_ms=\(String(format: "%.4f", afterElapsedMs)) "
                + "speedup=\(String(format: "%.1f", speedup))x"
        )
        #expect(beforeDispatches.load(ordering: .relaxed) == chunks)
        #expect(afterDispatches.load(ordering: .relaxed) == 0)
        #expect(afterElapsedMs < beforeElapsedMs, "gated output lane must beat unconditional MainDelivery().later per chunk")
    }

    @Test func terminalSurfaceHighThroughputOutputAndScrollbarScheduleZeroIdleWakeups() async throws {
        _ = NSApplication.shared
        _ = GhosttyRuntime.shared
        let io = ScriptedTerminalIO(answersTerminalQueries: false)
        let session = TerminalSession(io: io)
        defer { io.finish() }
        let surfaceView = session.surfaceView
        let lane = try #require(surfaceView.lane, "libghostty created no surface")

        let chunk = Data("frame 120hz kitty graphics / high throughput terminal line\r\n".utf8)
        let chunks = 500
        let clock = ContinuousClock()
        let elapsed = await clock.measure {
            for _ in 0..<chunks {
                lane.processOutput(chunk)
            }
            await lane.drained()
        }
        // Also simulate 120 rapid scrollbar updates (1 second at 120 Hz) while copy mode & link hover are idle.
        for offset in 0..<120 {
            _ = surfaceView.applyAction(.scrollbar(TerminalScrollbar(totalRows: 10_000, offsetRows: UInt64(offset), visibleRows: 40)))
        }
        await lane.drained()

        let elapsedMs = Self.millis(elapsed)
        let wakeups = surfaceView.linkViewportMoveGate.scheduledDispatches
        let copyModeAllocated = surfaceView.copyModeStorage != nil
        print(
            "BENCH-120HZ terminal_surface_500_chunks chunks=\(chunks) "
                + "drain_ms=\(String(format: "%.2f", elapsedMs)) "
                + "link_wakeups=\(wakeups) copy_mode_allocated=\(copyModeAllocated)"
        )
        #expect(wakeups == 0, "idle terminal output and scroll must schedule zero MainActor wrapped-link wakeups")
        #expect(!copyModeAllocated, "idle output and scroll must not eagerly initialize TerminalCopyMode")
        #expect(session.model.scrollbar == TerminalScrollbar(totalRows: 10_000, offsetRows: 119, visibleRows: 40))
    }

    private nonisolated static func millis(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000.0 + Double(c.attoseconds) / 1_000_000_000_000_000.0
    }
}
