import CmuxNextCompat
import CmuxNextSettings
import CmuxNextWakeups
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The kept tail a seed draws first (``AgentPaneMetalSide/seed(_:)``, ``AgentPaneTailCache``), as a page of records.
extension AgentPaneMetalSide {
    /// A kept tail as the feed takes it: one page of records and its chat's harness (``tailBatch(_:)``).
    typealias Batch = (frame: String, harness: String?)

    /// Chat `session`'s kept tail off memory, read and handed to `feed` without the main thread: at launch the main
    /// thread is busy building the window and the page, and the seed's task waited 220 ms for it to start and resume
    /// while its read took under a millisecond (cmux23 on 5794fc8: "tail file (wait 0 read 0 parse 0) 220"). The feed
    /// takes it only while `session` is still the chat it expects (``AgentPaneMetalFeed/expect(_:)``, which the seed
    /// sets first on every path); `done` gets the step for `place_steps` on the main thread.
    nonisolated static func seedFromDisk(_ session: String, file: URL?, feed: AgentPaneMetalFeed?, since: Date,
                                         done: @escaping @MainActor @Sendable (String) -> Void) {
        // task-owner: one read of one chat's kept tail, handed to the feed that expects it; nothing awaits it.
        Task.detached(priority: .userInitiated) {
            let kept = await AgentPaneMetalSide.keptTail(session, file: file, since: since)
            if let batch = kept.batch { feed?.seed(batch.frame, session: session, harness: batch.harness) }
            let how = kept.how
            MainDelivery().run { done(how) }
        }
    }

    /// Chat `session`'s kept tail as a page of records: its file (``fileTail(_:since:)``), else the tail disk's read;
    /// and which, with the file read's times (`place_steps`).
    nonisolated static func keptTail(_ session: String, file: URL?, since: Date = Date()) async -> (batch: Batch?, how: String) {
        if let file, let read = await fileTail(file, since: since) { return (read.batch, "tail file (\(read.times))") }
        let tail = await AgentPaneTailCache.shared.diskTail(for: session)
        return (tail.flatMap(batch), tail == nil ? "tail none" : "tail disk")
    }

    /// Chat `session`'s kept tail read from its file now, at the priority of a frame the reader waits on, made into
    /// the page of records the feed takes; nil when there is no file or it does not read whole (the tail disk's own
    /// read then). Not queued on the tail disk's utility queue behind the launch's prewarm
    /// (``AgentPaneTailCache/prewarmRecentFromDisk``, 211 ms of a 283 ms cover on cmux23), and parsed once with
    /// `JSONSerialization`, not decoded into a `JSONValue` and encoded again for the feed. `times`: ms after `since`
    /// when the read began, and how long it read and parsed. Never removes or writes the file.
    nonisolated static func fileTail(_ file: URL, since: Date = Date()) async -> (batch: Batch, times: String)? {
        // task-owner: one read of one file, awaited by the seed that asked for it.
        await Task.detached(priority: .userInitiated) { () -> (batch: Batch, times: String)? in
            let began = Date()
            guard let data = try? Data(blockingContentsOf: file), data.count <= AgentPaneTailCache.bytes else { return nil }
            let read = Date()
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let events = object["events"] as? [[String: Any]], events.count <= AgentPaneTailCache.events,
                  let batch = AgentPaneMetalSide.tailBatch(object) else { return nil }
            let ms = { (from: Date, to: Date) in Int(to.timeIntervalSince(from) * 1000) }
            return (batch, "start \(ms(since, began)) read \(ms(began, read)) parse \(ms(read, Date()))")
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
