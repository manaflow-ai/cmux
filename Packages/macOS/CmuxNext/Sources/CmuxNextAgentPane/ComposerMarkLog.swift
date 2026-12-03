public import CmuxNextSettings
public import Foundation
import CmuxNextCompat
import os

/// What the composer's real use cost, kept for agents to read back without driving the app (webviews
/// composerReadback.ts reports `pane.composerMark`; `cmux app chat perf --recent` reads it through
/// `agent.chat.perf {"recent": N}`, AgentChatPerfControl). The chat composer is a web page with no
/// accessibility elements and a covered page paints nothing, so the page measures its own frames
/// during real use and this keeps the last ``capacity`` marks and writes each to the system log
/// (subsystem `com.cmuxterm.app.next`, category `composer.mark`).
///
/// A mark is a kind, a duration, counts and sizes. Never message text, file names or paths: the
/// decoder (cmux-agent-pane-policy page_request.rs) reads no such key, and this type has no place for one.
public nonisolated final class ComposerMarkLog: Sendable {
    // lint:allow singleton: one process-wide ring; every chat page of every tab reports into it and the
    // control socket reads it, with no object that owns both.
    public static let shared = ComposerMarkLog()
    /// The marks kept; the oldest go first.
    public static let capacity = 500

    public struct Mark: Sendable, Equatable {
        /// `send` (the send action to the sent bubble's first drawn frame) or `attach` (a file dropped,
        /// pasted or picked to the frame drawing its chip or preview).
        public var kind: String
        public var milliseconds: Double
        /// Whether the frame was drawn at all (an undrawn mark waited out the page's limit).
        public var drawn: Bool
        /// Files in the drop (`attach`), their total bytes.
        public var count: Int
        public var bytes: Int
        /// `drop`, `paste`, `choose` or `other`.
        public var via: String
        /// `attach`: whether Send was enabled in the frame that drew the chip.
        public var sendEnabled: Bool
        public var at: Date

        public init(kind: String, milliseconds: Double, drawn: Bool, count: Int, bytes: Int, via: String, sendEnabled: Bool, at: Date = Date()) {
            self.kind = kind
            self.milliseconds = milliseconds
            self.drawn = drawn
            self.count = count
            self.bytes = bytes
            self.via = via
            self.sendEnabled = sendEnabled
            self.at = at
        }

        public var json: JSONValue {
            .object([
                "kind": .string(kind),
                "ms": .number(milliseconds),
                "drawn": .bool(drawn),
                "count": .number(Double(count)),
                "bytes": .number(Double(bytes)),
                "via": .string(via),
                "send_enabled": .bool(sendEnabled),
                "at_epoch_ms": .number((at.timeIntervalSince1970 * 1_000).rounded()),
            ])
        }
    }

    // Lock carve-out: a synchronous append from the main actor and a copy from the control task, no I/O under it.
    private let marks = Mutex([Mark]())
    private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "composer.mark")

    public init() {}

    public func record(_ mark: Mark) {
        marks.withLock { marks in
            marks.append(mark)
            if marks.count > Self.capacity { marks.removeFirst(marks.count - Self.capacity) }
        }
        // A structured line the system log keeps on a NIGHTLY: numbers and words only.
        logger.info("composer.mark kind=\(mark.kind, privacy: .public) ms=\(mark.milliseconds, privacy: .public) drawn=\(mark.drawn, privacy: .public) count=\(mark.count, privacy: .public) bytes=\(mark.bytes, privacy: .public) via=\(mark.via, privacy: .public) send_enabled=\(mark.sendEnabled, privacy: .public)")
    }

    /// The newest `limit` marks, oldest first.
    public func recent(limit: Int) -> [Mark] {
        marks.withLock { Array($0.suffix(max(0, limit))) }
    }

    /// The `recent` read of `agent.chat.perf`: `{recent: [...], capacity}`. The CLI computes the percentiles.
    public func report(limit: Int) -> JSONValue {
        .object([
            "recent": .array(recent(limit: limit).map(\.json)),
            "capacity": .number(Double(Self.capacity)),
        ])
    }
}
