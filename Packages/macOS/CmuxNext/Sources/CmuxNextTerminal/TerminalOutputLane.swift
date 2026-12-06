import Foundation
import CmuxNextWakeups
import GhosttyNextKit
import CmuxNextCompat
import os

/// Serial, non-main lane for every call that must be serialized with
/// `ghostty_surface_process_output` (ghostty.h:1373-1380, :1589):
/// output, grid locks and GHOSTSNP snapshot restores.
///
/// `process_output` takes the renderer-state mutex synchronously, so it runs
/// off the main thread (cmux-tui-contract.md 3.2).
///
/// Bounded (state-audit.md T1/T2): ``waitForCapacity()`` suspends the
/// session's event loop while more than `highWater` bytes wait to be parsed,
/// so backpressure reaches the attachment instead of piling up here, and
/// ``drained()`` waits for the backlog without blocking the main thread.
/// ``close(then:)`` hands the surface's teardown to the lane and never waits:
/// queued work is skipped from then on, and the lane frees the surface on the
/// main thread once the chunk in flight returns.
nonisolated final class TerminalOutputLane: @unchecked Sendable {
    let highWater: Int
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "terminal")
    private let queue: DispatchQueue
    /// Touched only on `queue`.
    private var surface: ghostty_surface_t?
    private let closing = Atomic<Bool>(false)
    /// The last READY restore succeeded. Written on `queue`; history after a
    /// failed READY is skipped until the next READY.
    private let readyRestored = Atomic<Bool>(false)
    /// Whether the last READY restored (read after ``drained()``).
    var lastReadyRestored: Bool { readyRestored.load(ordering: .acquiring) }
    /// Result of the last local-history restore (a
    /// `ghostty_surface_local_history_result_e`; read after ``drained()``).
    private let localHistoryResult = Atomic<Int32>(Int32(GHOSTTY_SURFACE_LOCAL_HISTORY_ERROR.rawValue))
    var lastLocalHistoryResult: Int32 { localHistoryResult.load(ordering: .acquiring) }
    /// Ghostty's alternate screen was active after the last parsed chunk that could change it (``noteScreen(_:after:)``).
    private let alternateScreen = Atomic<Bool>(false)
    /// Which parsed chunks need the alternate-screen read (``noteScreen(_:after:)``). Touched only on `queue`.
    private var screenWatch = TerminalScreenSwitchWatch()
    /// Whether a full-screen program draws the screen (Ghostty's alternate screen is active), as of the last parsed
    /// output. Lock-free, any thread: the resize hold reads it on main (``TerminalSurfaceView/programHoldTicks``, RESIZE
    /// P0 15), where Ghostty's own read (`ghostty_surface_grid_metrics`) would wait for the renderer-state mutex.
    var showsAlternateScreen: Bool { alternateScreen.load(ordering: .acquiring) }

    private struct Backlog {
        var bytes = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let backlog = Mutex(Backlog())
    /// The layer whose frames show this lane's output (the typing probe's ``TypingLatencyProbe/Mark/contents``).
    let frameLayer: ObjectIdentifier?
    /// The terminal's predictive echo engine (nil: it does not predict). It sees each chunk right after Ghostty
    /// parsed it, in stream order, so the overlay never reads a cursor that has not moved for bytes the engine saw.
    let prediction: TerminalEchoPrediction?

    init(surface: ghostty_surface_t, label: String, highWater: Int = 2 << 20, frameLayer: ObjectIdentifier? = nil,
         prediction: TerminalEchoPrediction? = nil) {
        self.surface = surface
        self.frameLayer = frameLayer
        self.prediction = prediction
        self.highWater = highWater
        self.queue = DispatchQueue(label: label, qos: .userInteractive)
    }

    /// Set (on the main actor) once ``hideCursor()`` wrote to this surface: a later replay (a revived
    /// terminal) goes into a new surface, with its program's own cursor state.
    private(set) var cursorHidden = false

    /// A terminal whose process ended, or that never got one (no free PTY), takes no input, so its surface
    /// draws no cursor. Ghostty draws the cursor from the terminal's state and has no switch of its own, so
    /// the surface takes DECTCEM off, in stream order. Straight to the surface: it is not the remote's
    /// output, so no echo prediction and no latency marks see it.
    func hideCursor() {
        cursorHidden = true
        let mode = Data("\u{1b}[?25l".utf8)
        queue.async { [self] in
            guard let surface, !closing.load(ordering: .relaxed) else { return }
            mode.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                ghostty_surface_process_output(surface, base, UInt(buffer.count))
            }
        }
    }

    /// Bytes queued but not parsed yet.
    var pendingBytes: Int { backlog.withLock { $0.bytes } }

    /// `replacesScreen`: a VT replay of the whole screen, not output the remote sent after the keys typed (the echo
    /// engine starts over once it is parsed). An empty replay still replaces the screen (an empty terminal's, or a
    /// swapped-in surface's), so the engine starts over for it too; only plain output with no bytes is dropped.
    func processOutput(_ data: Data, replacesScreen: Bool = false) {
        guard !data.isEmpty || replacesScreen else { return }
        backlog.withLock { $0.bytes += data.count }
        queue.async { [self] in
            defer { parsed(data.count) }
            guard let surface, !closing.load(ordering: .relaxed) else { return }
            if !data.isEmpty {
                data.withUnsafeBytes { buffer in
                    guard let base = buffer.baseAddress?.assumingMemoryBound(to: CChar.self) else { return }
                    ghostty_surface_process_output(surface, base, UInt(buffer.count))
                }
            }
            if let prediction {
                // A replay starts the engine over, then its bytes set the modes they leave on (conceal, say).
                if replacesScreen { prediction.missedOutput(alternateScreen: Self.readsAlternateScreen(surface)) }
                prediction.output(data)
            }
            TypingLatencyProbe.shared.mark(.outputParsed, source: .object(ObjectIdentifier(self)), next: frameLayer.map(TypingLatencyProbe.Source.object))
            noteScreen(surface, after: data)
            #if DEBUG || CMUX_BENCH_HOOKS
            if NewTerminalTrace.shared.isArmed { NewTerminalTrace.shared.parsed(lane: ObjectIdentifier(self), data) }
            #endif
        }
    }

    /// Restores GHOSTSNP bytes (`ghostty_surface_restore_snapshot`) in
    /// stream order. Counted as backlog like output, so history pages push
    /// back on the IO the same way. A failed READY leaves the terminal as it
    /// was (logged); a failed history chunk keeps the pages applied so far.
    func restoreSnapshot(_ data: Data, phase: ghostty_surface_snapshot_phase_e) {
        guard !data.isEmpty else { return }
        backlog.withLock { $0.bytes += data.count }
        queue.async { [self] in
            defer { parsed(data.count) }
            guard let surface, !closing.load(ordering: .relaxed) else { return }
            let ready = phase == GHOSTTY_SURFACE_SNAPSHOT_READY
            guard ready || readyRestored.load(ordering: .relaxed) else { return }
            let restored = data.withUnsafeBytes { buffer -> Bool in
                guard let base = buffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return false }
                return ghostty_surface_restore_snapshot(surface, base, buffer.count, phase)
            }
            if ready { readyRestored.store(restored, ordering: .releasing) }
            if restored {
                noteScreen(surface, after: nil)
                prediction?.restoredSnapshot(alternateScreen: ready ? Self.readsAlternateScreen(surface) : nil)
            }
            #if DEBUG || CMUX_BENCH_HOOKS
            if NewTerminalTrace.shared.isArmed, restored { NewTerminalTrace.shared.parsed(lane: ObjectIdentifier(self), nil) }
            #endif
            if !restored {
                Self.logger.error("snapshot restore failed (phase \(phase.rawValue), \(data.count) bytes)")
            }
        }
    }

    /// Restores a READY cut at the owner's resize while keeping this
    /// terminal's history, reflowed by Ghostty to the new grid, when it
    /// matches the owner's check (`ghostty_surface_restore_snapshot_local_history`).
    /// A match restores with history; a mismatch restores the READY without
    /// history (the caller then asks for READY + history); an error changes
    /// nothing. History of a READY before it is abandoned either way.
    func restoreLocalHistory(_ data: Data, expectedRows: UInt64, digest: Data) {
        backlog.withLock { $0.bytes += data.count }
        queue.async { [self] in
            defer { parsed(data.count) }
            var result = Int32(GHOSTTY_SURFACE_LOCAL_HISTORY_ERROR.rawValue)
            defer { localHistoryResult.store(result, ordering: .releasing) }
            guard let surface, !closing.load(ordering: .relaxed) else { return }
            result = data.withUnsafeBytes { bytes -> Int32 in
                digest.withUnsafeBytes { check -> Int32 in
                    guard let base = bytes.bindMemory(to: UInt8.self).baseAddress,
                          let expected = check.bindMemory(to: UInt8.self).baseAddress else {
                        return Int32(GHOSTTY_SURFACE_LOCAL_HISTORY_ERROR.rawValue)
                    }
                    return Int32(ghostty_surface_restore_snapshot_local_history(
                        surface, base, bytes.count, expectedRows, expected, check.count))
                }
            }
            // A local READY replaces the old one: no history chunk may follow it.
            readyRestored.store(false, ordering: .releasing)
            noteScreen(surface, after: nil)
            prediction?.restoredSnapshot(alternateScreen: Self.readsAlternateScreen(surface))
            if result != Int32(GHOSTTY_SURFACE_LOCAL_HISTORY_RESTORED.rawValue) {
                Self.logger.error("local-history restore result \(result) (\(data.count) bytes)")
            }
        }
    }

    /// Returns once the unparsed backlog is at or below `highWater` (or the
    /// lane closed). The caller then queues its next chunk.
    func waitForCapacity() async {
        await withCheckedContinuation { (waiter: CheckedContinuation<Void, Never>) in
            let parked = backlog.withLock { backlog -> Bool in
                guard backlog.bytes > highWater, !closing.load(ordering: .relaxed) else { return false }
                backlog.waiters.append(waiter)
                return true
            }
            if !parked { waiter.resume() }
        }
    }

    /// Runs `body` on the lane with the live surface, or not at all after
    /// ``close()``.
    func perform(_ body: @escaping @Sendable (ghostty_surface_t) -> Void) {
        queue.async { [self] in
            guard let surface, !closing.load(ordering: .relaxed) else { return }
            body(surface)
        }
    }

    /// Runs `body` on the lane with the live surface, in stream order behind every chunk queued so far, and
    /// returns its value; nil after ``close(then:)`` (always resumes). For an output function that reads the
    /// parsed state (`ghostty_surface_screen_digest`).
    func read<Value: Sendable>(_ body: @escaping @Sendable (ghostty_surface_t) -> Value?) async -> Value? {
        await withCheckedContinuation { (done: CheckedContinuation<Value?, Never>) in
            queue.async { [self] in
                guard let surface, !closing.load(ordering: .relaxed) else { return done.resume(returning: nil) }
                done.resume(returning: body(surface))
            }
        }
    }

    /// Resumes once every chunk queued so far has been parsed. The session
    /// awaits this before a call that must observe the parsed state but is
    /// not lane-safe. The main thread never blocks on it.
    func drained() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { done.resume() }
        }
    }

    /// Closes the lane without waiting for it, then runs `teardown` (which frees the surface) on
    /// the main thread after the chunk in flight returns. Call on the main actor when the
    /// surface's view goes away.
    ///
    /// The main thread must not wait for the lane here: the chunk in flight can be inside
    /// Ghostty's parse of a flood of titles or bells, blocked on the 64-slot app mailbox
    /// (`surfaceMessageWriter` pushes with `.forever`) that only the main thread's
    /// `ghostty_app_tick` empties. Queued output and ``perform(_:)`` work is skipped from now on:
    /// the closed pane has no view for its titles and bells. The lane's last block drops the
    /// surface, so nothing on the lane touches it after `teardown` frees it.
    func close(then teardown: TerminalSurfaceTeardown) {
        closing.store(true, ordering: .relaxed)
        let waiters = backlog.withLock { backlog -> [CheckedContinuation<Void, Never>] in
            defer { backlog.waiters = [] }
            return backlog.waiters
        }
        waiters.forEach { $0.resume() }
        queue.async { [self] in
            surface = nil
            MainDelivery().run { teardown.run() }
        }
    }

    /// Whether a full-screen program owns the parsed screen (read on the lane, after the parse).
    private static func readsAlternateScreen(_ surface: ghostty_surface_t) -> Bool {
        var metrics = ghostty_surface_grid_metrics_s()
        return ghostty_surface_grid_metrics(surface, &metrics) && metrics.alternate_screen
    }

    /// On `queue`, after `surface` parsed `data` (nil: a snapshot restore, which can change anything): reads whether
    /// Ghostty's alternate screen is active when the chunk could have changed it (``TerminalScreenSwitchWatch``), so a
    /// chunk that cannot switch the screen (typed echo, plain output) costs one byte scan and no lock.
    private func noteScreen(_ surface: ghostty_surface_t, after data: Data?) {
        guard screenWatch.needsRead(after: data) else { return }
        var metrics = ghostty_surface_grid_metrics_s()
        // False while an unlocked grid's resize is in flight: the screen did not change then.
        let read = ghostty_surface_grid_metrics(surface, &metrics)
        screenWatch.readFinished(read)
        guard read else { return }
        alternateScreen.store(metrics.alternate_screen, ordering: .releasing)
    }

    private func parsed(_ count: Int) {
        let waiters = backlog.withLock { backlog -> [CheckedContinuation<Void, Never>] in
            backlog.bytes -= count
            guard backlog.bytes <= highWater, !backlog.waiters.isEmpty else { return [] }
            defer { backlog.waiters = [] }
            return backlog.waiters
        }
        waiters.forEach { $0.resume() }
    }
}
