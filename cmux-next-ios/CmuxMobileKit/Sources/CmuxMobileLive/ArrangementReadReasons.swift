import CmuxTelemetryUplink
import Foundation
import os

/// Why one line read its Mac's arrangement (`list-personal`, and the sidebar document) again, and what
/// the Mac's event stream brought meanwhile.
///
/// A pair with 1,215 workspaces read `list-personal` whole 38 times while its Mac added 100
/// workspaces (1.5 Mbit/s, 2026-12-15), and its timeline could not say which event made each read
/// (the phone's rows carried requests and bytes, no event names). Each cause is counted where the
/// list marks the arrangement stale, and said with the read it led to: one log line always, and on
/// the session timeline (only while it is on) one `list`/`arrangement_read` row, one
/// `arrangement_cause` row per cause and one `mac_events` row per event name with its lines and bytes.
///
/// Words only: a cause is one of this file's constants or a daemon event's name (a protocol
/// identifier); nothing a person wrote.
final class ArrangementReadReasons: Sendable {
    private struct Counted: Sendable {
        var count = 0
        var bytes = 0
    }

    private struct State: Sendable {
        var causes: [String: Int] = [:]
        var order: [String] = []
        /// Coarse events by name since the last read: a cause only when the line reads for them (`coarse_event`).
        var coarse: [String: Int] = [:]
        var events: [String: Counted] = [:]
        var saidEvents = ContinuousClock.now
        var reads: [Read] = []
    }

    /// One arrangement read and the causes counted before it (the newest 64; tests and diagnostics).
    struct Read: Sendable, Equatable {
        var whole: Bool
        var causes: [String: Int]
    }

    var reads: [Read] { state.withLock { $0.reads } }

    // lint:allow lock - counters only; the region never suspends.
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// The arrangement was marked stale for `cause`.
    func stale(_ cause: String) {
        state.withLock { state in
            if state.causes[cause] == nil { state.order.append(cause) }
            state.causes[cause, default: 0] += 1
        }
    }

    /// One line of the Mac's event stream. A coarse one (`DaemonEvent.treeChanged`) is counted by its
    /// name, and said with a read it led to; every line counts for its name's bytes while the
    /// timeline is on.
    func line(_ data: Data, coarse: Bool, macID: String?) {
        let timeline = SessionTimeline.shared.isOn
        guard coarse || timeline else { return }
        let name = Self.eventName(data)
        if coarse { state.withLock { $0.coarse[name, default: 0] += 1 } }
        guard timeline else { return }
        let due = state.withLock { state -> [String: Counted]? in
            state.events[name, default: Counted()].count += 1
            state.events[name, default: Counted()].bytes += data.count
            guard ContinuousClock.now - state.saidEvents >= .seconds(5) else { return nil }
            defer { state.events = [:]; state.saidEvents = .now }
            return state.events
        }
        if let due { Self.say(events: due, macID: macID) }
    }

    /// The arrangement was read: what the read was for, and what it cost.
    func read(macID: String?, personalBytes: Int?, unchanged: Bool, documentRead: Bool) {
        let taken = state.withLock { state -> (causes: [(String, Int)], events: [String: Counted]) in
            var causes = state.order.map { ($0, state.causes[$0] ?? 0) }
            // The coarse events behind `coarse_event`, by name.
            if state.causes["coarse_event"] != nil {
                causes += state.coarse.sorted { $0.key < $1.key }.map { ("event_" + $0.key, $0.value) }
            }
            state.coarse = [:]
            let events = state.events
            state.causes = [:]
            state.order = []
            state.events = [:]
            state.saidEvents = .now
            state.reads.append(Read(whole: personalBytes != nil && !unchanged, causes: Dictionary(uniqueKeysWithValues: causes)))
            if state.reads.count > 64 { state.reads.removeFirst(state.reads.count - 64) }
            return (causes, events)
        }
        let said = taken.causes.map { "\($0.0)x\($0.1)" }.joined(separator: ",")
        let kind = personalBytes == nil ? "failed" : (unchanged ? "unchanged" : "whole")
        WorkspaceSync.listLog.notice("workspaces arrangement: list-personal \(kind, privacy: .public) bytes=\(personalBytes ?? -1, privacy: .public) document_read=\(documentRead, privacy: .public) causes=\(said.isEmpty ? "none" : said, privacy: .public)")
        guard SessionTimeline.shared.isOn else { return }
        var codes: [String: TimelineWord] = ["state": personalBytes == nil ? "failed" : (unchanged ? "unchanged" : "whole"),
                                             "trigger": .id(taken.causes.first?.0 ?? "none"),
                                             "rule": documentRead ? "document_read" : "document_held"]
        if let macID { codes["mac"] = .hash(macID) }
        SessionTimeline.shared.emit(.list, "arrangement_read", codes: codes,
                                    numbers: ["bytes": Double(personalBytes ?? 0), "count": Double(taken.causes.count)])
        for (cause, count) in taken.causes {
            var codes: [String: TimelineWord] = ["trigger": .id(cause)]
            if let macID { codes["mac"] = .hash(macID) }
            SessionTimeline.shared.emit(.list, "arrangement_cause", codes: codes, numbers: ["count": Double(count)])
        }
        Self.say(events: taken.events, macID: macID)
    }

    private static func say(events: [String: Counted], macID: String?) {
        for (name, counted) in events.sorted(by: { $0.value.bytes > $1.value.bytes }) {
            var codes: [String: TimelineWord] = ["trigger": .id(name)]
            if let macID { codes["mac"] = .hash(macID) }
            SessionTimeline.shared.emit(.list, "mac_events", codes: codes,
                                        numbers: ["count": Double(counted.count), "bytes": Double(counted.bytes)])
        }
    }

    /// Why a `personal-changed` event was not merged into the reply held (`PersonalRowsFollow.Step.reread`).
    /// `held` is the revision of the reply held, when the Mac's replies name one.
    static func personalReread(_ line: Data, held: Int?) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return "personal_unreadable" }
        if object["workspaces"] == nil { return "personal_no_change_set" }
        if let held, let previous = object["previous_revision"] as? Int, previous != held {
            return previous > held ? "personal_revision_gap" : "personal_revision_behind"
        }
        return "personal_not_applied"
    }

    /// The `event` of one event line: read from its first bytes when it is there (the daemon writes
    /// its keys in order, so a short event starts with it), else by parsing the line.
    static func eventName(_ line: Data) -> String {
        let marker = Data("\"event\":\"".utf8)
        if let found = line.prefix(96).range(of: marker) {
            let rest = line[found.upperBound...].prefix(41)
            if let end = rest.firstIndex(of: UInt8(ascii: "\"")), end > rest.startIndex,
               let name = String(data: rest[..<end], encoding: .utf8) { return name }
        }
        let name = (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["event"] as? String ?? ""
        return name.isEmpty || name.utf8.count > 40 ? "other" : name
    }
}
