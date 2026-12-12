import CmuxTelemetryUplink
import Foundation

/// A Mac's rows on the session timeline: every change of what the list shows for it (live, last-known and
/// dimmed, loading, failed), with the rule that caused it, and how long dimmed rows stayed dimmed.
///
/// The rule is the data machine's event (``MacDataMachine/Event``): `restored` (the saved snapshot showed
/// first), `connecting`, `received` (the Mac's list arrived: rows undim), `failed`, `offline`, `disconnected`
/// (the link dropped or moved: live rows become last-known and dim).
enum MacDataTimeline {
    static func word(_ phase: MacDataMachine.Phase) -> TimelineWord {
        switch phase {
        case .loading: "loading"
        case .cached(let link):
            switch link {
            case .idle: "cached_idle"
            case .connecting: "cached_connecting"
            case .failed: "cached_failed"
            case .offline: "cached_offline"
            }
        case .live: "live"
        case .empty: "empty"
        case .failed: "failed"
        case .offline: "offline"
        case .idle: "idle"
        }
    }

    static func rule(_ event: MacDataMachine.Event) -> TimelineWord {
        switch event {
        case .restored: "restored"
        case .connecting: "connecting"
        case .received: "received"
        case .failed: "failed"
        case .offline: "offline"
        case .disconnected: "disconnected"
        }
    }

    static func changed(from: MacDataMachine.Phase, to: MacDataMachine.Phase, by event: MacDataMachine.Event, macID: String) {
        var numbers: [String: Double] = [:]
        if case .received(let count) = event { numbers["rows"] = Double(count) }
        if case .restored(let count, _) = event { numbers["rows"] = Double(count) }
        let codes: [String: TimelineWord] = ["mac": .hash(macID), "from": word(from), "to": word(to), "rule": rule(event)]
        SessionTimeline.shared.emit(.ui, "rows", codes: codes, numbers: numbers)
        // One span per Mac: `dim_shown` when its rows dim, `dim_hidden` with how long when they undim.
        if from.isStale != to.isStale {
            SessionTimeline.shared.setShown("dim", key: macID, state: to.isStale ? "dimmed" : nil, codes: codes)
        }
    }
}
