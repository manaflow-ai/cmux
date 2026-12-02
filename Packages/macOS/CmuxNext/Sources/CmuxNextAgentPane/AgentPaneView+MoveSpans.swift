import AppKit

/// A view up the chain that takes ``AgentPaneView``'s reparent spans (tabs-keep-speed: Cmd-T's `install.add`, a
/// spare page moved into its pane, is 3-4 ms idle and this names the hooks inside it). The app's pane hands them to
/// its bench recorder, which keeps them only while a `debug.new_tab` bench records.
@MainActor
public protocol AgentPaneMoveSpanSink: AnyObject {
    func agentPaneMoveSpan(_ name: String, milliseconds: Double)
}

extension AgentPaneView {
    /// Runs `body` and hands its main-thread time to the nearest ``AgentPaneMoveSpanSink`` ancestor (none: just runs it).
    func moveSpan<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        var view = superview
        while let next = view, !(next is AgentPaneMoveSpanSink) { view = next.superview }
        guard let sink = view as? AgentPaneMoveSpanSink else { return try body() }
        let start = ContinuousClock.now
        defer {
            let d = ContinuousClock.now - start
            sink.agentPaneMoveSpan(name, milliseconds: Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15)
        }
        return try body()
    }
}
