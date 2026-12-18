public import Foundation

/// One GHOSTSNP snapshot event of a snapshot attach (`terminal-snapshot-v1`
/// and `terminal-snapshot-history-v1`; cmux-tui `server/terminal_snapshot.rs`).
///
/// A `ready` frame holds the READY prefix: the host's grid, both screens,
/// modes, colors and the unfinished escape sequence at its cut. Restore it
/// in place of the terminal state, then feed later output. `history` frames
/// follow their READY (same `generation` and `offset`); their bytes,
/// concatenated, continue that snapshot through FINISH (the scrollback).
public struct TerminalSnapshotFrame: Sendable, Hashable {
    public enum Phase: String, Sendable, Hashable {
        case ready
        case history
    }

    public var phase: Phase
    /// The host's grid generation at the cut.
    public var generation: UInt64
    /// Host byte offset of the PTY output stream at the cut.
    public var offset: UInt64
    /// GHOSTSNP format version.
    public var version: UInt16
    /// The snapshot's grid (`ready` only).
    public var cols: Int?
    public var rows: Int?
    public var colors: TerminalColors?
    /// A READY cut exactly at a host resize (`history: "local"`,
    /// `terminal-snapshot-local-history-v1`): the view reflows its own
    /// history and checks it against this. nil: history follows as chunks.
    public var localHistory: TerminalLocalHistoryCheck?
    public var data: Data

    public init(phase: Phase, generation: UInt64, offset: UInt64, version: UInt16,
                cols: Int? = nil, rows: Int? = nil, colors: TerminalColors? = nil,
                localHistory: TerminalLocalHistoryCheck? = nil, data: Data) {
        self.phase = phase
        self.generation = generation
        self.offset = offset
        self.version = version
        self.cols = cols
        self.rows = rows
        self.colors = colors
        self.localHistory = localHistory
        self.data = data
    }
}

/// One decoded attach line and the grid generation it carries (`output` of
/// a snapshot attach), before ``TerminalSnapshotSequencer`` admits it.
struct DecodedAttachLine: Sendable, Equatable {
    var event: TerminalChannelEvent
    var generation: UInt64?
    /// An `attach-frames-v1` OUTPUT frame's stream offset of its first byte (frames carry no
    /// generation; the offset places them against the READY's cut instead).
    var frameOffset: UInt64?
}

/// The one owner of snapshot order on an attach stream (runs on the reader
/// thread, in stream order).
///
/// - Output tagged with a generation older than the last READY belongs to a
///   screen that READY replaced: dropped.
/// - History continues only the READY with the same cut (generation and
///   offset); pages of a replaced READY would land above the wrong screen.
/// - An OUTPUT frame (untagged, `attach-frames-v1`) keeps only its bytes at or
///   after the last READY's cut offset.
/// - A screen digest from before the last READY's cut (an older generation,
///   or the same one at an earlier offset) describes a screen that READY
///   replaced: dropped, so it can never ask for a repair of a fresh screen.
/// - Everything else passes unchanged, so a byte-replay attach (no
///   snapshot, untagged output) is unaffected.
struct TerminalSnapshotSequencer: Sendable {
    private(set) var generation: UInt64?
    private var cut: (generation: UInt64, offset: UInt64)?

    mutating func admit(_ line: DecodedAttachLine) -> TerminalChannelEvent? {
        switch line.event {
        case .snapshot(let frame) where frame.phase == .ready:
            generation = frame.generation
            cut = (frame.generation, frame.offset)
            return line.event
        case .snapshot(let frame):
            guard let cut, cut.generation == frame.generation, cut.offset == frame.offset else { return nil }
            return line.event
        case .output(let data, let colors):
            if let generation, let tagged = line.generation, tagged < generation { return nil }
            // A frame's bytes before the last READY's cut are already in that READY's screen.
            if let start = line.frameOffset, let cut, start < cut.offset {
                let skip = cut.offset - start
                guard skip < UInt64(truncatingIfNeeded: data.count) else { return nil }
                return .output(Data(data.dropFirst(Int(truncatingIfNeeded: skip))), colors: colors)
            }
            return line.event
        case .digest(let digest):
            if let cut, (digest.generation, digest.offset) < (cut.generation, cut.offset) { return nil }
            return line.event
        default:
            return line.event
        }
    }
}
