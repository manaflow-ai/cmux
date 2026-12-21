import CmuxNextCompat
import CmuxNextSettings
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The kept tail a seed draws first (``AgentPaneMetalSide/seed(_:)``, ``AgentPaneTailCache``), as a page of records.
extension AgentPaneMetalSide {
    /// A kept tail as the feed takes it: one page of records and its chat's harness (``tailBatch(_:)``).
    typealias Batch = (frame: String, harness: String?)

    /// Chat `session`'s kept tail off memory (``seed(_:)`` took that) as a page of records: its file
    /// (``fileTail(_:)``), else the tail disk's read; and which, with the file read's times (`place_steps`).
    nonisolated static func keptTail(_ session: String, file: URL?) async -> (batch: Batch?, how: String) {
        if let file, let read = await fileTail(file) { return (read.batch, "tail file (\(read.times))") }
        let tail = await AgentPaneTailCache.shared.diskTail(for: session)
        return (tail.flatMap(batch), tail == nil ? "tail none" : "tail disk")
    }

    /// Chat `session`'s kept tail read from its file now, at the priority of a frame the reader waits on, made into
    /// the page of records the feed takes off the main thread; nil when there is no file or it does not read whole
    /// (the tail disk's own read then). Not queued on the tail disk's utility queue behind the launch's prewarm
    /// (``AgentPaneTailCache/prewarmRecentFromDisk``, 211 ms of a 283 ms cover on cmux23), and parsed once with
    /// `JSONSerialization`: decoding it into a `JSONValue` and encoding that again for the feed took most of the
    /// 215-255 ms "tail file" step that still held the cover (verify on 558bb23). `times`: ms waiting for a thread,
    /// reading, parsing. Never removes or writes the file.
    nonisolated static func fileTail(_ file: URL) async -> (batch: Batch, times: String)? {
        let asked = Date()
        // task-owner: one read of one file, awaited by the seed that asked for it.
        return await Task.detached(priority: .userInitiated) { () -> (batch: Batch, times: String)? in
            let began = Date()
            guard let data = try? Data(blockingContentsOf: file), data.count <= AgentPaneTailCache.bytes else { return nil }
            let read = Date()
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let events = object["events"] as? [[String: Any]], events.count <= AgentPaneTailCache.events,
                  let batch = AgentPaneMetalSide.tailBatch(object) else { return nil }
            let ms = { (from: Date, to: Date) in Int(to.timeIntervalSince(from) * 1000) }
            return (batch, "wait \(ms(asked, began)) read \(ms(began, read)) parse \(ms(read, Date()))")
        }.value
    }

    func take(_ batch: Batch, session: String) {
        feed?.take([batch.frame], session: session, harness: batch.harness)
    }

    /// A tail kept in memory or on the tail disk as a page of records.
    nonisolated static func batch(_ tail: JSONValue) -> Batch? {
        (tail.foundationObject as? [String: Any]).flatMap(tailBatch)
    }

    /// A kept tail (webviews tailCache.ts `KeptTail`) as one page of records, and its chat's harness (its summary's),
    /// which comes with the records so a failure card's first frame names it (verify on 7ca739a: a switch drew "The
    /// provider refused The agent's credentials" a frame before "Claude Code's").
    nonisolated static func tailBatch(_ object: [String: Any]) -> Batch? {
        var events = object["events"] as? [[String: Any]] ?? []
        if let opener = object["turnOpener"] as? [String: Any] { events.insert(opener, at: 0) }
        guard !events.isEmpty, let frame = try? JSONSerialization.data(withJSONObject: ["result": ["events": events]])
        else { return nil }
        return (String(decoding: frame, as: UTF8.self), (object["summary"] as? [String: Any])?["harness"] as? String)
    }
}
#endif
