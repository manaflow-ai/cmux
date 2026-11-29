public import Foundation
import os

/// Where a settings reload's time went, for `debug.themes` "reload": when the file watcher saw a
/// save, when the reload began on the main actor, when the file read finished, when the repaint
/// committed and when the load was applied. Wall-clock seconds (Unix epoch), so a probe can lay
/// them beside its own screenshots. The last few reloads only; stamping is a lock and a store.
public enum ThemeReloadTimeline {
    public enum Step: String, CaseIterable, Sendable {
        /// The watcher's event, on its own queue.
        case watcher
        /// `requestReload` on the main actor: the hop's wait is the main thread's.
        case main
        /// The detached read and parse came back to the main actor.
        case read
        /// The first `ThemeRepaint` commit after the read ended.
        case repaint
        /// `adopt` finished: the load is applied.
        case applied
    }

    public struct Entry: Sendable, Equatable {
        public var at: [Step: Double] = [:]
        /// Watcher events folded into this reload before it started on main.
        public var coalesced = 0
        /// The repaint commit's own time, in milliseconds.
        public var repaintMilliseconds: Double?
    }

    static let capacity = 8
    private static let entries = OSAllocatedUnfairLock<[Entry]>(initialState: [])

    /// A save seen: opens a reload, or folds into the one waiting for main.
    public static func watcherFired(now: Date = Date()) {
        entries.withLock { list in
            if let last = list.indices.last, list[last].at[.applied] == nil, list[last].at[.main] == nil {
                list[last].coalesced += 1
                return
            }
            list.append(Entry(at: [.watcher: now.timeIntervalSince1970]))
            if list.count > capacity { list.removeFirst(list.count - capacity) }
        }
    }

    /// Stamps `step` on the open reload, once; nothing when no watcher event opened one.
    public static func mark(_ step: Step, now: Date = Date()) {
        entries.withLock { list in
            guard let last = list.indices.last, list[last].at[.applied] == nil, list[last].at[step] == nil else { return }
            list[last].at[step] = now.timeIntervalSince1970
        }
    }

    /// A repaint commit that started at `started` ended now: the open reload's repaint, once it has read.
    static func repaintCommitted(started: Date, now: Date = Date()) {
        entries.withLock { list in
            guard let last = list.indices.last, list[last].at[.applied] == nil, list[last].at[.read] != nil,
                  list[last].at[.repaint] == nil else { return }
            list[last].at[.repaint] = now.timeIntervalSince1970
            list[last].repaintMilliseconds = now.timeIntervalSince(started) * 1000
        }
    }

    /// Oldest first.
    public static var recent: [Entry] { entries.withLock { $0 } }

    static func reset() { entries.withLock { $0 = [] } }
}
