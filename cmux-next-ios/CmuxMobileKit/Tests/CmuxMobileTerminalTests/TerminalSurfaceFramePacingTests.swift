#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxMobileTerminal

/// iOS renderer audit follow-up (2026-10-26): libghostty had no display
/// link on iOS, so its renderer had no vsync and drew one Metal frame per
/// output batch: 190-270 frames a second on a 120 Hz iPhone under heavy
/// output (verify/terminal-flood.md), frames no screen can show. The Mac
/// renderer paces draws with a CVDisplayLink; on iOS a CADisplayLink now
/// does: a busy terminal draws at most once per display refresh.
///
/// Through the real Ghostty surface and its render counters.
@MainActor
@Suite(.serialized) struct TerminalSurfaceFramePacingTests {
    static func feed(_ surface: TerminalSurfaceView, _ data: Data) async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            surface.feed(data, completion: { done.resume() })
        }
    }

    /// One small output batch, as the daemon sends them (4 KiB events).
    static func batch(_ n: Int) -> Data {
        Data((0..<48).map { "batch \(n) line \($0) " + String(repeating: "y", count: 60) + "\r\n" }.joined().utf8)
    }

    /// A count of batches, from any thread: those Ghostty parsed (on the
    /// output queue) or those whose completion ran (on the main thread).
    /// `allParsed(n)` returns once the count reaches `n`.
    final class Parsed: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var target = Int.max
        private var waiter: CheckedContinuation<Void, Never>?
        func add() {
            let done: CheckedContinuation<Void, Never>? = lock.withLock {
                count += 1
                guard count >= target, let w = waiter else { return nil }
                waiter = nil
                return w
            }
            done?.resume()
        }
        var value: Int { lock.withLock { count } }
        /// Returns once `n` batches are parsed.
        func allParsed(_ n: Int) async {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let now: Bool = lock.withLock {
                    if count >= n { return true }
                    target = n
                    waiter = c
                    return false
                }
                if now { c.resume() }
            }
        }
    }

    @Test func busyOutputDrawsAtMostOneFramePerDisplayRefresh() async throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let surface = TerminalSurfaceView(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        window.addSubview(surface)
        try #require(surface.surface != nil, "libghostty created no surface")

        await Self.feed(surface, Data("ready\r\n".utf8))
        let readyDeadline = ContinuousClock.now.advanced(by: .seconds(5))
        while surface.renderedFrames == 0, ContinuousClock.now < readyDeadline {
            try await Task.sleep(for: .milliseconds(20)) // test: polls the render counter until a deadline
        }
        try #require(surface.renderedFrames > 0, "the surface never drew")
        try await Task.sleep(for: .milliseconds(300)) // test: frames already requested land

        // Output batches back to back: every batch is queued on the surface's
        // output queue at once, so how fast Ghostty parses them does not
        // depend on the main actor. A full kit run keeps the main actor busy
        // with its other suites: feeding one batch per main-actor round trip
        // parsed 5 batches in a second, and waiting on main-thread completions
        // to refill a 64-batch window parsed exactly 64 (base run 46208101480),
        // too few to outrun the display, and the test proved nothing.
        let refresh = Double(window.screen.maximumFramesPerSecond)
        let total = max(Int(refresh * 4), 240)
        let parsed = Parsed()
        let completed = Parsed()
        let before = surface.renderedFrames
        let start = ContinuousClock.now
        for n in 0..<total {
            surface.feed(Self.batch(n), transform: { data in
                parsed.add()
                return data
            }, completion: { completed.add() })
        }
        await parsed.allParsed(total)
        let parseTook = start.duration(to: .now)
        let batches = parsed.value
        // Each batch's main-thread completion asks for a draw; once they all
        // ran, the frame they asked for lands within a refresh or two.
        await completed.allParsed(total)
        let drawDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while surface.renderedFrames == before, ContinuousClock.now < drawDeadline {
            try await Task.sleep(for: .milliseconds(10)) // test: polls the render counter until a deadline
        }
        let took = start.duration(to: .now)
        let frames = surface.renderedFrames - before
        func seconds(_ d: Duration) -> Double {
            Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
        }
        let elapsed = seconds(took)
        let fps = Double(frames) / elapsed
        let rate = Double(batches) / seconds(parseTook)
        print("FRAME-PACING batches=\(batches) frames=\(frames) seconds=\(String(format: "%.3f", elapsed)) fps=\(String(format: "%.1f", fps)) display=\(Int(refresh))Hz")

        #expect(frames > 0, "busy output drew nothing")
        // One frame per refresh, plus the first frame after idle and a
        // little scheduling slack. A slow runner only widens this ceiling.
        let budget = UInt64((elapsed * refresh * 1.1).rounded(.up)) + 3
        #expect(frames <= budget, "\(frames) frames in \(elapsed) s (\(Int(fps)) per second) on a \(Int(refresh)) Hz display, \(batches) batches; at most \(budget)")
        // The ceiling alone proves pacing only when output outran the
        // display. An unpaced renderer draws one frame per batch, so frames
        // at most half the batches show the batches were coalesced onto
        // display refreshes, whatever the runner's speed. A starved simulator
        // (run 46215961868: 240 batches parsed in 9 s, 26 a second, 4 frames)
        // cannot outrun 60 Hz, yet its 4 frames for 240 batches still show
        // the pacing; only a run that neither outran the display nor
        // coalesced proves nothing.
        let outran = rate > refresh * 2
        let coalesced = frames * 2 <= UInt64(batches)
        #expect(outran || coalesced, "\(frames) frames for \(batches) batches parsed at \(Int(rate)) per second on a \(Int(refresh)) Hz display: output did not outrun the display and was not coalesced, so the test proves nothing")
    }
}
#endif
