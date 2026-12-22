import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// `debug.metal_transcript` `replay`: a saved chat's records (a session page's `{"events": [...]}`, or the bare list)
/// sent again into a live pane's chat one by one, `gap` ms apart, as its daemon streams them, so the React page and
/// the Metal side beside it draw the same live turn: a reply a message cuts into, shell calls arriving mid-turn.
extension AgentPaneMetalSide {
    /// Each record gets the pane's session, the next seq after the chat's newest, an `at` of now plus its place, and
    /// its turn, prompt, message, segment and tool ids prefixed so a second replay never repeats the first's.
    /// Returns the pane's session and how many records go in; they finish arriving `gap` x count ms later.
    static func replay(_ json: String, gap: Int, session: String?) -> (session: String, frames: Int)? {
        guard let pane = panes.first(where: {
            side(of: $0, create: false)?.on == true && (session == nil || $0.model.sessionId == session)
        }), let id = pane.model.sessionId, let socket = pane.model.transport.socket,
            let side = side(of: pane, create: false),
            let parsed = try? JSONSerialization.jsonObject(with: Data(json.utf8)) else { return nil }
        let records = (parsed as? [[String: Any]]) ?? ((parsed as? [String: Any])?["events"] as? [[String: Any]]) ?? []
        let start = Int(Date().timeIntervalSince1970 * 1000), first = side.newestSeq, tag = "replay-\(side.newestSeq)-"
        let frames = records.enumerated().compactMap { index, record -> String? in
            var params = Self.tagged(record, tag) as? [String: Any] ?? [:]
            params["sessionId"] = id
            params["seq"] = first + index + 1
            params["at"] = start + index * gap
            let frame: [String: Any] = ["jsonrpc": "2.0", "method": "_acpmux/event", "params": params]
            return (try? JSONSerialization.data(withJSONObject: frame)).map { String(decoding: $0, as: UTF8.self) }
        }
        Task { // On the side's actor (main), where a socket's frames arrive.
            for (index, frame) in frames.enumerated() {
                // wakeup-allow: a DEBUG replay's pacing, one record per gap and ending with the last, never a wait.
                if index > 0 { try? await Task.sleep(for: .milliseconds(gap)) }
                socket.receiveLocalReply(frame)
            }
        }
        return (id, frames.count)
    }

    private static let taggedKeys: Set<String> = ["turnId", "promptId", "messageId", "toolCallId", "segment"]

    private static func tagged(_ value: Any, _ tag: String) -> Any {
        if let list = value as? [Any] { return list.map { tagged($0, tag) } }
        guard let object = value as? [String: Any] else { return value }
        var out: [String: Any] = [:]
        for (key, inner) in object {
            out[key] = taggedKeys.contains(key) ? (inner as? String).map { tag + $0 } ?? inner : tagged(inner, tag)
        }
        return out
    }
}
#endif
