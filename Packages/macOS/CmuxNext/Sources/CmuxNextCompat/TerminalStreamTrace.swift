public import Foundation
import os

/// A sequence-level trace of terminal attach streams, for a check that must say where output stopped (R15 of
/// remote-space-ssh-live.py: lines a host printed after its daemon restarted never showed). Off unless a DEBUG app was
/// launched with `CMUX_NEXT_TERMINAL_STREAM_TRACE=1`; then each attach open, line read, line dropped, backpressure
/// pause and close (the attachment) and each output handed to the renderer (the session) is one `notice` line in
/// category `terminal.stream`, which the unified log keeps. Off, a call is one read of a constant.
public nonisolated enum TerminalStreamTrace {
    public static let isOn: Bool = {
        #if DEBUG
        ProcessInfo.processInfo.environment["CMUX_NEXT_TERMINAL_STREAM_TRACE"] == "1"
        #else
        false
        #endif
    }()

    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "terminal.stream")

    public static func note(_ text: @autoclosure () -> String) {
        guard isOn else { return }
        let line = text()
        logger.notice("\(line, privacy: .public)")
    }

    /// The last printable characters of `data` (where a numbered line ends), so a trace line places the output.
    public static func tail(_ data: Data) -> String {
        String(decoding: data.suffix(28), as: UTF8.self).map { $0.isASCII && !$0.isNewline && $0 != "\u{1b}" ? $0 : "." }
            .reduce(into: "") { $0.append($1) }
    }
}
