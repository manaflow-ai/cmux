import CmuxNextCompat
import CmuxNextSettings
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The kept tail a seed draws first (``AgentPaneMetalSide/seed(_:)``, ``AgentPaneTailCache``), as a page of records.
extension AgentPaneMetalSide {
    /// Chat `session`'s kept tail off memory (``seed(_:)`` took that): its file (``fileTail(_:)``), else the tail disk's
    /// read; and which (`place_steps`).
    nonisolated static func keptTail(_ session: String, file: URL?) async -> (tail: JSONValue?, how: String) {
        if let file, let tail = await fileTail(file) { return (tail, "tail file") }
        let tail = await AgentPaneTailCache.shared.diskTail(for: session)
        return (tail, tail == nil ? "tail none" : "tail disk")
    }

    /// Chat `session`'s kept tail read from its file now, at the priority of a frame the reader waits on, or nil (no
    /// file, or one that does not read whole: the tail disk's own read then). Not queued on the tail disk's utility
    /// queue, behind the launch's prewarm of the recent chats' tails (``AgentPaneTailCache/prewarmRecentFromDisk``):
    /// there the read took 211 ms of a 283 ms cover on a cold launch (cmux23, place_steps), while React drew its
    /// copy (``AgentPaneChatSnapshots``, read at user-initiated). Never removes or writes the file.
    nonisolated static func fileTail(_ file: URL) async -> JSONValue? {
        // task-owner: one read of one file, awaited by the seed that asked for it.
        await Task.detached(priority: .userInitiated) {
            guard let data = try? Data(blockingContentsOf: file), data.count <= AgentPaneTailCache.bytes,
                  let tail = try? JSONDecoder().decode(JSONValue.self, from: data), AgentPaneTailCache.holds(tail)
            else { return nil }
            return tail
        }.value
    }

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
