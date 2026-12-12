public import Foundation
import os

/// Where a settings reload's time went, for `debug.themes` "reload": when a file watcher saw the
/// save, when the reload began on the main actor, when the read came back, when `adopt` finished
/// (the theme's repaints commit inside it, `ThemeRepaint` at depth 0) and when the daemon's
/// theme-slot answer landed. Unix seconds, so a probe on the same Mac lays them beside its own
/// screenshots. The last few reloads only; a stamp is a lock and a store.
public final class ThemeReloadTimeline: Sendable {
    public enum Step: String, CaseIterable, Sendable {
        /// The watcher's event, on its own queue.
        case watcher
        /// `requestReload` on the main actor: the wait from `watcher` is the main thread's.
        case main
        /// The detached read and parse came back to the main actor.
        case read
        /// `adopt` finished: the load applied and its repaints committed.
        case applied
        /// The daemon's theme-slot answer was set (its repaint commits then), after `applied`.
        case slots
    }

    public struct Entry: Sendable, Equatable {
        public var at: [Step: Double] = [:]
        /// Watcher events folded into this reload before it started on main.
        public var coalesced = 0
    }

    static let capacity = 8
    /// How long after `applied` a slot answer still counts as its reload's.
    static let slotsWindow: TimeInterval = 2
    // carve-out: stamped from watcher queues and the main actor; an actor hop would delay the stamp it records.
    private let entries = OSAllocatedUnfairLock<[Entry]>(initialState: [])

    public init() {}

    /// A save seen: opens a reload, or folds into the one waiting for main.
    public func watcherFired(now: Date = Date()) {
        entries.withLock { list in
            if let last = list.indices.last, list[last].at[.applied] == nil, list[last].at[.main] == nil {
                list[last].coalesced += 1
                return
            }
            list.append(Entry(at: [.watcher: now.timeIntervalSince1970]))
            if list.count > Self.capacity { list.removeFirst(list.count - Self.capacity) }
        }
    }

    /// Stamps `step` on the latest reload, once: before `applied` while it is open, `slots` within
    /// ``slotsWindow`` after it. Nothing when no watcher event opened one.
    public func mark(_ step: Step, now: Date = Date()) {
        entries.withLock { list in
            guard let last = list.indices.last, list[last].at[step] == nil else { return }
            let applied = list[last].at[.applied]
            if step == .slots {
                guard let applied, now.timeIntervalSince1970 - applied < Self.slotsWindow else { return }
            } else if applied != nil {
                return
            }
            list[last].at[step] = now.timeIntervalSince1970
        }
    }

    /// Oldest first.
    public var recent: [Entry] { entries.withLock { $0 } }

    /// `debug.themes` "reload": per reload each step's Unix seconds and `coalesced`, oldest first.
    public var report: JSONValue {
        .array(recent.map { entry in
            var row = Dictionary(uniqueKeysWithValues: entry.at.map { ($0.key.rawValue, JSONValue.number($0.value)) })
            row["coalesced"] = .number(Double(entry.coalesced))
            return .object(row)
        })
    }
}
