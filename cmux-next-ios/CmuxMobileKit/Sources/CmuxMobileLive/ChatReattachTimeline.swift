import CmuxTelemetryUplink
import Foundation

/// How an open chat caught up when its channel came back, as the session timeline says it: once per
/// catch-up of a chat that already held records, `hub`/`chat_reattach`. Nothing is said for a chat's
/// first open, and nothing for an account without the timeline (``SessionTimeline/isOn``).
///
/// The question it answers per reconnect is whether the chat resumed (asked only for the records after
/// the last one it holds) or was read again from its newest page, and what that cost.
struct ChatReattach: Equatable, Sendable {
    /// How the records reached the chat.
    enum State: String, Sendable {
        /// One read after the last record held brought every record since.
        case resumed
        /// The newest records after the last one held show now; the ones between fill in behind them
        /// (`hub`/`chat_gap` says what that cost).
        case tail
        /// Read forward from the last record held in several requests.
        case forward
        /// What the chat showed was dropped and its newest page read as an open's.
        case reread
        /// A request failed; the retry says what happened next.
        case failed
    }

    /// What started the catch-up.
    enum Trigger: String, Sendable {
        /// The channel came back (a new link, or a new channel on the same one).
        case link
        /// The Mac said it dropped records to this connection (`_acpmux/lagged`).
        case lag
        /// A failed catch-up tried again.
        case retry
        /// The chat opened on its kept copy and reads what came since.
        case kept
    }

    /// Why a chat was read again instead of resumed.
    enum Reread: String, Sendable {
        /// The kept copy is more than one page behind the Mac's log.
        case keptTooOld = "kept_too_old"
        /// The Mac's log ends before records this chat holds.
        case rewound
    }

    var state: State
    var trigger: Trigger
    var reread: Reread?
    /// Requests made (`_acpmux/attach` and `_acpmux/events`).
    var requests = 0
    /// Records the requests brought.
    var records = 0
    /// Records the Mac's log held past the last one this chat had (0: unknown).
    var behind = 0

    /// True when nothing the chat held was read again.
    var resumed: Bool { state == .resumed || state == .tail || state == .forward }

    /// Says it on the timeline, when that is on.
    func emit(macID: String, since began: ContinuousClock.Instant) {
        guard SessionTimeline.shared.isOn else { return }
        var codes: [String: TimelineWord] = [
            "mac": .hash(macID), "state": .id(state.rawValue), "trigger": .id(trigger.rawValue),
        ]
        if let reread { codes["rule"] = .id(reread.rawValue) }
        SessionTimeline.shared.emit(.hub, "chat_reattach", codes: codes,
                                    numbers: ["pages": Double(requests), "rows": Double(records), "count": Double(behind),
                                              "ms": (ContinuousClock.now - began).timelineMs],
                                    flags: ["resumed": resumed, "ok": state != .failed])
    }

    /// A reconnect gap's last page is in (`hub`/`chat_gap`): what filling it took after the newest
    /// records showed.
    static func gapFilled(macID: String, requests: Int, records: Int, since began: ContinuousClock.Instant) {
        guard SessionTimeline.shared.isOn else { return }
        SessionTimeline.shared.emit(.hub, "chat_gap", codes: ["mac": .hash(macID)],
                                    numbers: ["pages": Double(requests), "rows": Double(records),
                                              "ms": (ContinuousClock.now - began).timelineMs])
    }
}
