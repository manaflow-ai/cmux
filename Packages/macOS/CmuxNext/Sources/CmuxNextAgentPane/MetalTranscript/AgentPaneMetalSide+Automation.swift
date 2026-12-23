import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxMetalTranscriptCore

/// `debug.metal_transcript`'s reach into the live sides (``AgentPaneMetalDebug``): records injected into a chat, a
/// press on a Metal control, a click on the React page, and the sides' views.
extension AgentPaneMetalSide {
    /// `debug.metal_transcript` `inject`: `items` as the daemon's records into the chat of the pane showing
    /// `session` (or the first pane with a Metal side), so the page and the Metal side draw the same records.
    /// Returns the pane's session and how many frames went in.
    static func inject(_ items: [TranscriptItem], session: String?) -> (session: String, frames: Int)? {
        guard let pane = panes.first(where: {
            side(of: $0, create: false)?.on == true && (session == nil || $0.model.sessionId == session)
        }), let id = pane.model.sessionId, let socket = pane.model.transport.socket,
            let side = side(of: pane, create: false) else { return nil }
        var records = AgentPaneMetalInject(session: id, after: side.newestSeq)
        records.add(items)
        records.finishTurn()
        for frame in records.frames { socket.receiveLocalReply(frame) }
        return (id, records.frames.count)
    }

    /// `debug.metal_transcript` `press`: the control at `point` (from the top-left of `session`'s live side, else the
    /// shown one's) runs as a click's would. Returns its action.
    static func press(at point: CGPoint, session: String?) -> String? {
        guard let view = shownPane(session).flatMap({ side(of: $0, create: false)?.view }),
              let ref = view.surface.viewport.control(at: point),
              let (_, control) = view.surface.document.control(ref) else { return nil }
        view.press(ref)
        return control.action
    }

    /// `debug.metal_transcript` `page_click`: a click on the `nth` (default the last) element matching `selector` in
    /// `session`'s live side's React page, else the shown one's.
    static func clickPage(_ selector: String, nth: Int?, session: String?) -> Bool {
        guard let pane = shownPane(session),
              let data = try? JSONSerialization.data(withJSONObject: [selector]) else { return false }
        let json = String(decoding: data, as: UTF8.self).dropFirst().dropLast()
        let index = nth.map(String.init) ?? "all.length - 1"
        pane.evaluateScript("(() => { const all = document.querySelectorAll(\(json)); all[\(index)]?.click(); })();")
        return true
    }

    /// Which side `press` reads for `session`, for its reply when nothing is there: the chat, its size, its scroll.
    static func pressTarget(_ session: String?) -> String {
        guard let pane = shownPane(session), let view = side(of: pane, create: false)?.view else { return "no live side" }
        let size = view.bounds.size, offset = view.surface.viewport.offset
        return "\(pane.model.sessionId ?? "-") \(Int(size.width))x\(Int(size.height)) at \(Int(offset))"
    }

    /// `session`'s live side, else the one on screen, else the first: other workspaces' sides stay live.
    static func shownPane(_ session: String?) -> AgentPaneView? {
        let live = panes.compactMap { pane in side(of: pane, create: false).flatMap { $0.on ? (pane, $0.view) : nil } }
        let named = session.flatMap { id in live.first { $0.0.model.sessionId == id } }
        let shown = live.first { $0.1.window?.isVisible == true && !$0.1.isHiddenOrHasHiddenAncestor }
        return (named ?? shown ?? live.first)?.0
    }

    /// Every live side's view (DEBUG automation: `debug.metal_transcript` `select`).
    static var views: [MetalTranscriptNSView] { panes.compactMap { side(of: $0, create: false) }.filter(\.on).map(\.view) }
    static var paneCount: Int { views.count }
}

extension AgentPaneMetalPageRows {
    /// Where each live side's rows come from, for `debug.metal_transcript`'s state.
    static var states: [String] {
        AgentPaneMetalSide.panes.compactMap { AgentPaneMetalSide.side(of: $0, create: false)?.rows }.map { rows in
            guard let drawn = rows.drawn else { return "records" }
            let sorted = rows.costs.sorted(), at = { (part: Double) in sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * part)] }
            return String(format: "page list %d, %d rows, %d changes, ms p50 %.2f p95 %.2f max %.2f", drawn, rows.side?.view.surface.document.items.count ?? 0,
                          rows.changes, at(0.5), at(0.95), at(1))
        }
    }
}
#endif
