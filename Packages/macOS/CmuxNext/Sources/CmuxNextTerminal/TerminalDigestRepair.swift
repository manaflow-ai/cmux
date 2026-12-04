import CmuxNextDesignTokens
import Foundation
import GhosttyNextKit
import os

/// The drift probe of one terminal session (lane T7, `terminal.digestRepair`): when this Mac's mirror silently
/// drifts from the daemon's terminal, the daemon's idle screen digest (two seconds after output goes idle) no
/// longer matches the surface's own, read on the output lane at the same point of the stream. The probe then logs
/// which rows differ and asks for a fresh snapshot (`snapshot-request`, reason `digest_mismatch`), at most once per
/// 5 s; a mismatch that survives the repair's snapshot is logged once ("did not converge") and the terminal is not
/// repaired again this session (``TerminalScreenDigestCheck``).
///
/// Ordering: the digest is an event of the stream, handled on the main actor after every earlier event, and the
/// surface's digest is read on the output lane behind every chunk, grid lock and restore queued before it, so both
/// describe the same bytes. A digest older than the last READY never gets here (the attach's snapshot sequencer
/// drops it, and a READY drops queued digests); the host sends none while a READY's history is still owed, and
/// history never changes the active screen.
///
/// The log line (subsystem `com.cmuxterm.app.next`, category `terminal.digest`), `key=value` fields:
/// `digest repair terminal=<id> mac_grid=<cols>x<rows> daemon_grid=<cols>x<rows> mac_alt=<0|1> daemon_alt=<0|1>
/// mac_cursor=<x>,<y> daemon_cursor=<x>,<y> since_grid_ms=<ms|-> since_restore_ms=<ms|-> differing_rows=<n>
/// rows=<i,j,...|-> repairs=<n>`; a give-up starts `digest repair did not converge` with the same fields.
@MainActor
final class TerminalDigestRepair {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "terminal.digest")

    private(set) var rule = TerminalScreenDigestCheck()
    /// When the owner's grid last changed and a READY last restored (the log line's ages).
    private var lastGridChange: ContinuousClock.Instant?
    private var lastReadyRestore: ContinuousClock.Instant?
    /// Whether the probe runs, read at each digest (a live switch); tests replace it.
    var enabled: @MainActor () -> Bool = { VariantSwitch.terminalDigestRepair.current == "on" }

    /// The `debug.surfaces` counters: idle digests compared, snapshots asked for, and whether the probe gave up on
    /// this terminal after a repair that did not converge.
    var diagnosticFields: [String: Any] {
        ["digest_checks": rule.checks, "digest_repairs": rule.repairs, "digest_repair_gave_up": rule.gaveUp]
    }

    /// The owner's grid changed (a `.resize`, or a local-history READY's reflow).
    func gridChanged() {
        lastGridChange = .now
    }

    /// A READY reached the session's surface (any: a repair's, a resize's, an attach's), restored or not: a
    /// repair whose READY fails to restore also ends in one give-up.
    func readyRestored() {
        lastReadyRestore = .now
        rule.readyRestored()
    }

    /// Compares `session`'s screen with the owner's idle digest and repairs a drift.
    func check(_ daemon: TerminalScreenDigestScreen, in session: TerminalSession) async {
        guard enabled(), session.surfaceHasContent, !rule.gaveUp, let lane = session.surfaceView.lane else { return }
        let capacity = max(daemon.rows, 1)
        guard let mac = await lane.read({ Self.readScreenDigest($0, capacity: capacity) }) else { return }
        // The surface may have been swapped (a replay) while the lane read it: that read is of another screen.
        guard session.surfaceView.lane === lane else { return }
        let now = ContinuousClock.now
        switch rule.decide(mac: mac, daemon: daemon, now: now) {
        case .match, .incomparable, .stopped, .rateLimited:
            return
        case .repair(let mismatch):
            let fields = logFields(mac: mac, daemon: daemon, mismatch: mismatch, terminal: Self.name(of: session), now: now)
            Self.logger.error("digest repair \(fields, privacy: .public)")
            session.input.resync(.digestMismatch)
        case .giveUp(let mismatch):
            let fields = logFields(mac: mac, daemon: daemon, mismatch: mismatch, terminal: Self.name(of: session), now: now)
            Self.logger.fault("digest repair did not converge \(fields, privacy: .public)")
        }
    }

    /// The log line's fields (see the type's docs).
    func logFields(mac: TerminalScreenDigestScreen, daemon: TerminalScreenDigestScreen,
                   mismatch: TerminalScreenDigestCheck.Mismatch, terminal: String, now: ContinuousClock.Instant) -> String {
        func ms(_ since: ContinuousClock.Instant?) -> String {
            guard let since else { return "-" }
            let elapsed = (now - since).components
            return String(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
        }
        let rows = mismatch.rows.map(String.init).joined(separator: ",")
        return [
            "terminal=\(terminal)",
            "mac_grid=\(mac.columns)x\(mac.rows)", "daemon_grid=\(daemon.columns)x\(daemon.rows)",
            "mac_alt=\(mac.alternate ? 1 : 0)", "daemon_alt=\(daemon.alternate ? 1 : 0)",
            "mac_cursor=\(mac.cursorX),\(mac.cursorY)", "daemon_cursor=\(daemon.cursorX),\(daemon.cursorY)",
            "since_grid_ms=\(ms(lastGridChange))", "since_restore_ms=\(ms(lastReadyRestore))",
            "differing_rows=\(mismatch.rowCount)", "rows=\(rows.isEmpty ? "-" : rows)",
            "repairs=\(rule.repairs)",
        ].joined(separator: " ")
    }

    /// The daemon terminal's name in the log: its identity, else its surface id, else the session object.
    private static func name(of session: TerminalSession) -> String {
        if let identity = session.terminalIdentity { return identity }
        if case .terminal(let surface)? = session.io.typingProbeSource { return "surface-\(surface)" }
        return "session-\(UInt(bitPattern: ObjectIdentifier(session).hashValue))"
    }

    /// On the output lane: the surface's screen digest (`ghostty_surface_screen_digest`), nil when Ghostty cannot
    /// compute it.
    nonisolated static func readScreenDigest(_ surface: ghostty_surface_t, capacity: Int) -> TerminalScreenDigestScreen? {
        var header = ghostty_surface_screen_digest_s()
        var hashes = [UInt64](repeating: 0, count: capacity)
        var complete = hashes.withUnsafeMutableBufferPointer {
            ghostty_surface_screen_digest(surface, &header, $0.baseAddress, $0.count)
        }
        if !complete, Int(header.rows) > capacity {
            hashes = [UInt64](repeating: 0, count: Int(header.rows))
            complete = hashes.withUnsafeMutableBufferPointer {
                ghostty_surface_screen_digest(surface, &header, $0.baseAddress, $0.count)
            }
        }
        guard complete else { return nil }
        return TerminalScreenDigestScreen(
            version: header.version, alternate: header.alternate, columns: Int(header.columns), rows: Int(header.rows),
            cursorX: Int(header.cursor_x), cursorY: Int(header.cursor_y), rowHashes: Array(hashes.prefix(Int(header.rows))))
    }
}
