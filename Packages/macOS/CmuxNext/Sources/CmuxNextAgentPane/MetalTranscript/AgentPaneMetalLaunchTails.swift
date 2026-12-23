import CmuxNextCompat
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// The kept tails of the chats the last quit left on screen, read and drawn into Metal transcript items from the
/// app's `main`, before any window exists, so a pane's first seed after a cold launch takes its chat's rows in the
/// turn it is laid out, as the React half takes its saved picture (``AgentPaneLaunchImages``), and the Metal half
/// is never covered after the window shows.
///
/// Before this, a seed read its tail off the main thread in under a millisecond, and the feed built its rows off it
/// too, but both handed the result back through the main queue, which the launch keeps busy with the window's
/// ordering and layout, the first frame's commit and Chromium's start: the reset waited 200-290 ms for its turn while
/// React already showed its picture (verify on 627660d: covered 207/224/288 ms after the window showed, "tail file
/// (start 0 read 0 parse 0)").
///
/// The ``files`` newest tail files (by modification time, under ``totalBytes``) are read here, each into a feed of its
/// own (``AgentPaneMetalFeed``) whose changes wait in a ``AgentPaneMetalRelay``; a side that seeds that chat first
/// takes the feed and its waiting reset with no main-queue hop (``take(_:)``). Each is taken once. Only while the
/// switch is on at launch (``AgentPaneMetalSwitch``); `CMUX_METAL_TRANSCRIPT_LAUNCH_TAIL=0` skips it (the old path,
/// to compare). The app's one is the tail cache's (``AgentPaneTailCache/metalLaunch``), started with the launch read
/// of the saved pages (``AgentPaneLaunchImages/prefetch(on:keep:mark:)``), before any window exists.
nonisolated final class AgentPaneMetalLaunchTails: Sendable {
    /// The most tail files read: the chats on screen at the last quit are the ones written last.
    static let files = 8
    /// The most bytes those files add up to.
    static let totalBytes = 6 * 1024 * 1024
    static let skipKey = "CMUX_METAL_TRANSCRIPT_LAUNCH_TAIL"

    /// A chat's feed, already given its kept tail, and the changes it made of it.
    struct Prepared: Sendable {
        let feed: AgentPaneMetalFeed
        let relay: AgentPaneMetalRelay
    }

    // concurrency-allow: the prepared feeds by chat, filled by the launch read and taken by seeds; no I/O under it.
    private let prepared = Mutex<[String: Prepared]>([:])

    init() {}

    /// Starts the app's read beside its state folder (where ``AgentPaneTailCache/disk`` keeps the tails), when the
    /// switch is on.
    @MainActor
    static func prefetch(beside state: URL) {
        guard AgentPaneMetalSwitch.atLaunch, ProcessInfo.processInfo.environment[skipKey] != "0" else { return }
        AgentPaneTailCache.shared.metalLaunch.start(state.appending(path: AgentPaneTailCache.directoryName, directoryHint: .isDirectory))
        AgentPaneTailCache.shared.metalRows.start(state.appending(path: AgentPaneMetalRowSnapshots.directoryName, directoryHint: .isDirectory))
    }

    /// Reads `directory`'s newest tails into feeds; the task ends once each feed made its rows (a test awaits it).
    @discardableResult
    func start(_ directory: URL) -> Task<Void, Never> {
        // task-owner: one bounded launch read of a few small files; what it prepares is taken by the panes' seeds.
        Task.detached(priority: .userInitiated) { [self] in
            var feeds: [AgentPaneMetalFeed] = []
            for file in Self.newest(in: directory) {
                guard let read = Self.read(file) else { continue }
                feeds.append(prepare(read.session, read.batch))
            }
            for feed in feeds { await feed.settled() }
        }
    }

    /// Hands `batch` to a new feed for `session`, whose reset waits in its relay.
    private func prepare(_ session: String, _ batch: AgentPaneMetalSide.Batch) -> AgentPaneMetalFeed {
        let relay = AgentPaneMetalRelay()
        let feed = AgentPaneMetalFeed { change, newest in relay.deliver(change, newest: newest) }
        feed.expect(session)
        feed.seed(batch.frame, session: session, harness: batch.harness)
        prepared.withLock { $0[session] = Prepared(feed: feed, relay: relay) }
        return feed
    }

    /// Chat `session`'s prepared feed, once; nil when the launch read none for it (or not yet).
    func take(_ session: String) -> Prepared? {
        prepared.withLock { $0.removeValue(forKey: session) }
    }

    /// The tail files in `directory`, newest first, at most ``files`` of them and ``totalBytes`` together.
    static func newest(in directory: URL) -> [URL] {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        guard let files = try? FileManager.checked.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)
        else { return [] }
        let dated = files.filter { $0.pathExtension == "json" }.map { file -> (URL, Date, Int) in
            let values = try? file.blockingResourceValues(forKeys: Set(keys))
            return (file, values?.contentModificationDate ?? .distantPast, values?.fileSize ?? 0)
        }.sorted { $0.1 > $1.1 }
        var out: [URL] = [], total = 0
        for (file, _, size) in dated where out.count < Self.files {
            guard size > 0, size <= AgentPaneTailCache.bytes, total + size <= Self.totalBytes else { continue }
            total += size
            out.append(file)
        }
        return out
    }

    /// A tail file's chat (its records' `sessionId`) and its records as the feed takes them; nil for a file that does
    /// not read whole or holds more than a tail does.
    static func read(_ file: URL) -> (session: String, batch: AgentPaneMetalSide.Batch)? {
        guard let data = try? Data(blockingContentsOf: file), data.count <= AgentPaneTailCache.bytes,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let events = object["events"] as? [[String: Any]], events.count <= AgentPaneTailCache.events,
              let session = events.lazy.compactMap({ $0["sessionId"] as? String }).first,
              let batch = AgentPaneMetalSide.tailBatch(object) else { return nil }
        return (session, batch)
    }
}

/// A prepared feed's changes (``AgentPaneMetalLaunchTails``): kept until a side takes the feed, then handed to it as
/// they come.
nonisolated final class AgentPaneMetalRelay: Sendable {
    typealias Change = (change: AgentPaneMetalFeed.Change, newest: Int)

    /// Where changes go once a side took the feed (a struct, so the lock never holds a bare closure).
    struct Target: Sendable {
        let deliver: @Sendable (AgentPaneMetalFeed.Change, Int) -> Void
    }

    private struct State {
        var waiting: [Change] = []
        /// When the first change was made: how long before its seed the chat's rows were ready.
        var ready: Date?
        var target: Target?
    }

    // concurrency-allow: the waiting changes and their target; delivered outside the lock, no I/O under it.
    private let state = Mutex(State())

    func deliver(_ change: AgentPaneMetalFeed.Change, newest: Int) {
        let target = state.withLock { state -> Target? in
            if let target = state.target { return target }
            state.waiting.append((change, newest))
            if state.ready == nil { state.ready = Date() }
            return nil
        }
        target?.deliver(change, newest)
    }

    /// Sends every later change to `target`; returns the ones made so far, in order, and when the first was.
    func attach(_ target: Target) -> (changes: [Change], ready: Date?) {
        state.withLock { state in
            state.target = target
            defer { state.waiting = [] }
            return (state.waiting, state.ready)
        }
    }
}
#endif

extension AgentPaneLaunchImages {
    /// The Metal transcript prototype's launch read of the kept tails (``AgentPaneMetalLaunchTails``), beside `pages`,
    /// the saved pages' folder in the app's state folder; nothing outside DEBUG and bench builds.
    static func prefetchMetalTranscript(beside pages: URL) {
        #if DEBUG || CMUX_BENCH_HOOKS
        AgentPaneMetalLaunchTails.prefetch(beside: pages.deletingLastPathComponent())
        #endif
    }
}
