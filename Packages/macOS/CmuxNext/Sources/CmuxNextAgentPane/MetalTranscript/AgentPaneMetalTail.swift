import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The kept tail a seed draws first (``AgentPaneMetalSide/seed(_:)``, ``AgentPaneTailCache``), as a page of records.
extension AgentPaneMetalSide {
    func take(_ tail: some Encodable, session: String) {
        guard let data = try? JSONEncoder().encode(tail),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let batch = Self.tailBatch(object) else { return }
        feed?.take([batch.frame], session: session, harness: batch.harness)
    }

    /// A kept tail (webviews tailCache.ts `KeptTail`) as one page of records, and its chat's harness (its summary's),
    /// which comes with the records so a failure card's first frame names it (verify on 7ca739a: a switch drew "The
    /// provider refused The agent's credentials" a frame before "Claude Code's").
    nonisolated static func tailBatch(_ object: [String: Any]) -> (frame: String, harness: String?)? {
        var events = object["events"] as? [[String: Any]] ?? []
        if let opener = object["turnOpener"] as? [String: Any] { events.insert(opener, at: 0) }
        guard !events.isEmpty, let frame = try? JSONSerialization.data(withJSONObject: ["result": ["events": events]])
        else { return nil }
        return (String(decoding: frame, as: UTF8.self), (object["summary"] as? [String: Any])?["harness"] as? String)
    }
}
#endif
