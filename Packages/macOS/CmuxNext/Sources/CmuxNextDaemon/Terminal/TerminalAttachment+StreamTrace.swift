import Foundation
import CmuxNextCompat

// The attach stream's lines for `TerminalStreamTrace` (off unless a DEBUG app runs with
// CMUX_NEXT_TERMINAL_STREAM_TRACE=1): where output stops between the daemon and the view.
extension TerminalAttachment {
    /// A line read: dropped by the decoder or its surface scope (`line` nil), dropped by the snapshot sequencer
    /// (`event` nil), or passed to the view's queue with its size, generation, frame offset and the queue's bytes.
    nonisolated static func trace(read name: String, bytes: Int, line: DecodedAttachLine?, event: TerminalChannelEvent?, attach: ObjectIdentifier,
                                  surface: SurfaceID, buffered: @autoclosure () -> Int) {
        guard TerminalStreamTrace.isOn else { return }
        let head = "attach=\(attach.hashValue) surface=\(surface.rawValue) line=\(name)"
        let tags = "gen=\(line?.generation.map(String.init) ?? "-") frame_offset=\(line?.frameOffset.map(String.init) ?? "-")"
        guard line != nil else { return TerminalStreamTrace.note("drop \(head) bytes=\(bytes) why=decode-or-scope") }
        guard let event else { return TerminalStreamTrace.note("drop \(head) why=sequencer \(tags)") }
        let detail = if case .output(let data, _) = event { "output bytes=\(data.count) tail=\(TerminalStreamTrace.tail(data))" }
            else { String(String(describing: event).prefix(60)) }
        TerminalStreamTrace.note("read \(head) \(detail) \(tags) buffered=\(buffered())")
    }

    /// The reader paused (`paused`) or resumed for backpressure.
    nonisolated static func trace(paused: Bool, _ surface: SurfaceID) {
        TerminalStreamTrace.note("\(paused ? "pause" : "resume") surface=\(surface.rawValue)")
    }

    /// The stream's connection closed.
    nonisolated static func trace(closed reason: Any, attach: ObjectIdentifier, surface: SurfaceID) {
        TerminalStreamTrace.note("close attach=\(attach.hashValue) surface=\(surface.rawValue) reason=\(String(describing: reason))")
    }

    /// The attach finished: what it asked for and which daemon generation answered.
    nonisolated static func trace(armed attach: ObjectIdentifier, target: Target, daemonGeneration: Any?, identity: Bool, frames: Bool) {
        TerminalStreamTrace.note("armed attach=\(attach.hashValue) surface=\(target.surface.rawValue) term=\(target.terminalResourceID?.rawValue ?? "-") "
            + "target_gen=\(String(describing: target.generation)) daemon_gen=\(String(describing: daemonGeneration)) identity=\(identity) frames=\(frames)")
    }
}
