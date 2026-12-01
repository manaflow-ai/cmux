#if os(iOS)
@testable import CmuxMobileFeed
@testable import CmuxMobileMarkdown
@testable import CmuxMobileDesign
import Darwin
import Foundation
import Testing
import UIKit

/// A row that scrolls in and is measured costs the moving Feed no frame: frame by frame from the display link, the
/// way listperf's autoscroll moves it, but in the kit. Each web row shows its text until the Feed is still, then
/// takes a web view that draws the body and reports its height; a row whose height changes while the Feed moves
/// re-lays the table out (`refreshRows`) in that frame and moves what the reader looks at.
/// In the bound suite (serialized with it: its teardown check counts every Feed the suite made).
extension FeedWebEngineBoundTests {
    /// One display frame of a driven scroll: the main thread's work since the last frame, and what the Feed did.
    struct ScrollFrame {
        var index: Int
        /// Since the last frame (ms), and what the display promised.
        var intervalMs: Double
        var nominalMs: Double
        /// CPU time the main thread used since the last frame (ms): the app's own work, which the host's load
        /// changes much less than the frame's wall time.
        var cpuMs: Double
        /// The Feed moved in this frame (its offset stepped).
        var moving: Bool
        /// Rows the list re-laid out in this frame (`rowsReconfigured`): a row that changed height.
        var resized: Int
        /// Rows on screen that held a web view at the frame's end.
        var held: Int
        /// Drawings revealed in this frame, and the paint signal's main-thread time in it (ms); nil: not counted.
        var reveals: Int?
        var paintMs: Double?
    }

    /// User plus system CPU time of the calling (main) thread, in seconds.
    static func mainThreadCPUSeconds() -> Double {
        let thread = mach_thread_self()
        defer { mach_port_deallocate(mach_task_self_, thread) }
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 0 }
        func seconds(_ value: time_value_t) -> Double { Double(value.seconds) + Double(value.microseconds) / 1_000_000 }
        return seconds(info.user_time) + seconds(info.system_time)
    }

    /// Moves the Feed `step(frame)` points in each of `frames` display frames (0 holds it still), from the display
    /// link as an autoscroll does, and records each frame.
    static func driveFrames(_ rig: Rig, frames: Int, step: @escaping (Int) -> CGFloat) async -> [ScrollFrame] {
        let table = rig.table, list = rig.list
        var recorded: [ScrollFrame] = []
        recorded.reserveCapacity(frames)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var tick = 0
            var lastTimestamp: CFTimeInterval?
            var lastCPU = mainThreadCPUSeconds()
            var lastReconfigured = list.rowsReconfigured
            var lastStep: CGFloat = 0
            var lastPaint = paintSignal()
            var token: FrameClock.Token?
            token = FrameClock.shared.subscribe { frame in
                let cpu = mainThreadCPUSeconds()
                let paint = paintSignal()
                if let lastTimestamp {
                    recorded.append(ScrollFrame(index: recorded.count, intervalMs: (frame.timestamp - lastTimestamp) * 1000,
                                                nominalMs: max(frame.nominal, 1.0 / 120) * 1000, cpuMs: (cpu - lastCPU) * 1000,
                                                moving: lastStep != 0, resized: list.rowsReconfigured - lastReconfigured,
                                                held: onScreenCells(table).filter(holdsWebView).count,
                                                reveals: paint.flatMap { now in lastPaint.map { now.answers - $0.answers } },
                                                paintMs: paint.flatMap { now in lastPaint.map { (now.seconds - $0.seconds) * 1000 } }))
                }
                lastPaint = paint
                lastTimestamp = frame.timestamp
                lastReconfigured = list.rowsReconfigured
                guard recorded.count < frames else {
                    if let token { FrameClock.shared.unsubscribe(token) }
                    token = nil
                    return done.resume()
                }
                let dy = step(tick)
                tick += 1
                let maxY = table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom
                let y = min(max(table.contentOffset.y + dy, -table.adjustedContentInset.top), maxY)
                lastStep = y - table.contentOffset.y
                if lastStep != 0 { table.contentOffset.y = y }
                // The frame's own bookkeeping is not the app's work.
                lastCPU = mainThreadCPUSeconds()
            }
        }
        return recorded
    }

    /// A drag with short pauses over rows the renderer has not measured, as a reader's is: each pause ends as soon as
    /// the rows on screen take web views (the Feed settled), so their bodies draw and report their heights after the
    /// Feed moves again. No frame the Feed moves in re-lays a row out for its new height (the reader's place moves
    /// under them, and that frame pays the table's relayout: 17 to 26 ms for five rows on this simulator), and no
    /// moving frame's main thread works past the frame's budget.
    @Test func aRowThatScrollsInAndMeasuresCostsTheMovingFeedNoFrame() async throws {
        // Bodies the renderer has not measured (no earlier test's height).
        await Self.withRig(rows: 90, "scroll-in", salt: " (\(UUID().uuidString.prefix(8)))") { rig in
            let table = rig.table
            // Eight times: 24 frames at 25 pt a frame (1,500 pt/s at 60 Hz, about two thirds of a screen), then still
            // until the list settles (150 to 300 ms after the last scroll) and a row on screen holds a web view, at most
            // 40 frames; then on at once. A last burst after the eighth pause.
            let burst = 24, pauses = 8, list = rig.list
            var phase = 0, inPhase = 0
            let frames = await Self.driveFrames(rig, frames: (burst + 40) * pauses + burst) { _ in
                inPhase += 1
                if phase % 2 == 0 {
                    if inPhase > burst, phase < pauses * 2 { phase += 1; inPhase = 0; return 0 }
                    return inPhase > burst ? 0 : 25
                }
                let attached = list.rowsSettled && Self.onScreenCells(table).contains(where: Self.holdsWebView)
                if attached || inPhase >= 40 { phase += 1; inPhase = 1; return 25 }
                return 0
            }
            // Then still, so the last measured heights go in before the teardown.
            await Self.settled(rig.window, rig.list)

            let moving = frames.filter(\.moving)
            // A frame that comes after the main thread stalled for longer than the Feed's settle time (150 ms after
            // the last scroll) follows a rest by the rule: the held heights may go in. Counted, not judged as moving.
            let stalls = moving.filter { $0.intervalMs > 150 }
            let resizedMoving = moving.filter { $0.intervalMs <= 150 && $0.resized > 0 }
            let budget = 1000.0 / 60
            // A moving frame with web work in it (a drawing revealed, a row re-laid out for its height, more rows on
            // screen holding a web view than the frame before) is held to the frame's budget. One with none is the Feed's own scroll, which other
            // suites' work in the same test process can push past it on a loaded runner: a 6-core CI Mac ran one with no
            // reveal, no resize and 0.04 ms of paint signal at 17.2 ms (moving median 8.6 ms
            // in that run, 0.9 ms in another on the same runner class).
            // That frame gets a quarter more; the slack makes this red less likely, it does not remove its cause. The
            // strict count is reported.
            let slack = budget / 4
            func webWork(_ f: ScrollFrame) -> Bool {
                let before = f.index > 0 ? frames[f.index - 1].held : f.held
                return (f.reveals ?? 0) > 0 || f.resized > 0 || f.held > before
            }
            let overBudget = moving.filter { $0.cpuMs > (webWork($0) ? budget : budget + slack) }
            let overStrict = moving.filter { $0.cpuMs > budget }
            let still = frames.filter { !$0.moving }
            let attachedInStops = still.map(\.held).max() ?? 0
            func percentile(_ values: [Double], _ p: Double) -> Double {
                let sorted = values.sorted()
                guard !sorted.isEmpty else { return 0 }
                return sorted[min(sorted.count - 1, max(0, Int((p * Double(sorted.count)).rounded(.up)) - 1))]
            }
            let cpu = moving.map(\.cpuMs)
            let hitches = moving.filter { $0.intervalMs > $0.nominalMs * 1.5 }
            var tsv = "frame\tinterval_ms\tnominal_ms\tcpu_ms\tmoving\tresized\theld\treveals\tpaint_ms\n"
            for f in frames {
                tsv += "\(f.index)\t\(String(format: "%.2f", f.intervalMs))\t\(String(format: "%.2f", f.nominalMs))\t\(String(format: "%.2f", f.cpuMs))\t\(f.moving)\t\(f.resized)\t\(f.held)"
                    + "\t\(f.reveals.map(String.init) ?? "")\t\(f.paintMs.map { String(format: "%.3f", $0) } ?? "")\n"
            }
            // The frames in which a web view's drawing was revealed (the paint signal's snapshot answered), moving or
            // still: the worst of them by main-thread time.
            let revealFrames = frames.filter { ($0.reveals ?? 0) > 0 }
            let worstReveal = revealFrames.max { $0.cpuMs < $1.cpuMs }
            let revealsOverBudget = revealFrames.filter { $0.cpuMs > budget }
            Attachment.record(tsv, named: "webbound-scroll-in-frames.tsv")
            func describe(_ f: ScrollFrame) -> String {
                "#\(f.index) cpu=\(String(format: "%.1f", f.cpuMs))ms interval=\(String(format: "%.1f", f.intervalMs))ms resized=\(f.resized) held=\(f.held)"
            }
            let worst = moving.sorted { $0.cpuMs > $1.cpuMs }.prefix(4).map(describe).joined(separator: "; ")
            Self.report("scroll-in", "frames=\(frames.count) moving=\(moving.count) stalls=\(stalls.count) attachedInStops=\(attachedInStops) "
                + "resizedMoving=\(resizedMoving.count) rowsResized=\(frames.map(\.resized).reduce(0, +)) "
                + "movingCPU p50=\(String(format: "%.2f", percentile(cpu, 0.5))) p99=\(String(format: "%.2f", percentile(cpu, 0.99))) "
                + "max=\(String(format: "%.2f", cpu.max() ?? 0)) overBudget=\(overBudget.count) overStrict=\(overStrict.count) hitches=\(hitches.count) "
                + "reveals=\(frames.compactMap(\.reveals).reduce(0, +)) movingReveals=\(moving.compactMap(\.reveals).reduce(0, +)) "
                + "paintMs total=\(String(format: "%.3f", frames.compactMap(\.paintMs).reduce(0, +))) maxFrame=\(String(format: "%.3f", frames.compactMap(\.paintMs).max() ?? 0)) "
                + "revealFrames=\(revealFrames.count) worstRevealFrame: \(worstReveal.map(describe) ?? "none") paintMs=\(String(format: "%.3f", worstReveal?.paintMs ?? 0)) "
                + "worst: \(worst)")
            #expect(moving.count >= burst * (pauses + 1) - 2, "the Feed moved in \(moving.count) frames, not \(burst * (pauses + 1))")
            #expect(attachedInStops > 0, "no row on screen took a web view while the Feed was still")
            let resizedList = resizedMoving.prefix(4).map(describe).joined(separator: "; ")
            let overList = overBudget.prefix(4).map(describe).joined(separator: "; ")
            #expect(resizedMoving.isEmpty, "\(resizedMoving.count) frames re-laid rows out for their measured heights while the Feed moved: \(resizedList)")
            #expect(overBudget.isEmpty, "\(overBudget.count) moving frames' main thread worked past the \(String(format: "%.1f", budget)) ms frame (\(String(format: "%.1f", budget + slack)) ms with no web work in it): \(overList)")
            // A reveal (two animation frames in the page, then a 1-pixel snapshot after the screen updates) costs its frame
            // no more than the budget either, moving or still.
            #expect(revealsOverBudget.isEmpty, "\(revealsOverBudget.count) frames that revealed a drawing worked past the frame: \(revealsOverBudget.prefix(4).map(describe).joined(separator: "; "))")
        }
    }
}
#endif
