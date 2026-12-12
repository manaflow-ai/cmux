import CmuxNextCompat
import CmuxNextWakeups

extension TerminalSession {
    /// The session took `event` from its IO (`TerminalStreamTrace`, off unless a DEBUG app runs with
    /// CMUX_NEXT_TERMINAL_STREAM_TRACE=1): output that goes to the renderer's lane (`toLane`) or any event the main
    /// actor handles, with the output's size and tail.
    nonisolated static func traceStream(_ event: TerminalIOEvent, source: TypingLatencyProbe.Source?, toLane: Bool) {
        guard TerminalStreamTrace.isOn else { return }
        let detail = if case .output(let data) = event { "output bytes=\(data.count) tail=\(TerminalStreamTrace.tail(data))" }
            else { String(String(describing: event).prefix(80)) }
        TerminalStreamTrace.note("session source=\(String(describing: source)) to_lane=\(toLane) \(detail)")
    }
}
