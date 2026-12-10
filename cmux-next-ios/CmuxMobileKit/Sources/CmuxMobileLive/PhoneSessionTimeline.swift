public import CmuxConnectivityTelemetry
public import CmuxTelemetryUplink
import Foundation
import OSLog
#if canImport(UIKit)
import UIKit
#endif

/// Starts the iPhone's verbose session timeline (docs/OBSERVABILITY.md "Session timeline") and keeps it on the
/// signed-in account: the service is asked whether the account is granted it (a verified manaflow.ai email),
/// and only then does anything record.
@MainActor
public enum PhoneSessionTimeline {
    private static var started = false
    private static var asking: Task<Void, Never>?
    private static var account: String?
    #if DEBUG
    /// A development run's stand-in for the service's answer, DEBUG builds only: `CMUX_TIMELINE_GRANT`
    /// (screenshots of each state), or a simulator a rig signed in by itself (the pairing rig). Each event is
    /// also written to the log, where the rig's evidence keeps it; the service still refuses the upload of an
    /// account it does not grant.
    private static let forcedGrant: SessionTimeline.Grant? = {
        let environment = ProcessInfo.processInfo.environment
        if let forced = environment["CMUX_TIMELINE_GRANT"].flatMap(SessionTimeline.Grant.init(rawValue:)) { return forced }
        #if targetEnvironment(simulator)
        if environment["CMUX_MOBILE_STACK_REFRESH_TOKEN"] != nil || environment["CMUX_MOBILE_STACK_EMAIL"] != nil { return .granted }
        #endif
        return nil
    }()
    #endif

    /// Call when the account resolves or changes. `userID` nil: signed out (or a mock): off, nothing kept.
    public static func follow(api: LiveAPI?, userID: String?) {
        let timeline = SessionTimeline.shared
        if !started {
            started = true
            var uplink: any TelemetrySubmitting = TelemetryUplink.shared
            #if DEBUG
            if forcedGrant != nil { uplink = RigEcho(next: uplink) }
            #endif
            timeline.configure(file: SessionTimeline.defaultFile(), uplink: uplink)
            timeline.setSwitch(on: SessionTimeline.storedSwitch())
            ConnectivityTelemetry.shared.addSink(ConnectivityTimeline.sink)
            NotificationCenter.default.addObserver(forName: SessionTimeline.didChange, object: nil, queue: nil) { _ in
                TelemetryUplink.shared.setTimeline(on: SessionTimeline.shared.isOn)
            }
            #if canImport(UIKit)
            let center = NotificationCenter.default
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                SessionTimeline.shared.emit(.app, "foreground")
            }
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                SessionTimeline.shared.emit(.app, "background")
                // task-owner: writes the ring once and ends.
                Task.detached(priority: .utility) { SessionTimeline.shared.persist() }
            }
            center.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { _ in
                SessionTimeline.shared.emit(.app, "memory_warning")
            }
            #endif
        }
        guard userID != account || asking == nil else { return }
        account = userID
        asking?.cancel()
        asking = nil
        #if DEBUG
        // A fleet run's stand-in for the service's answer (screenshots of each state, and a rig's ring file),
        // recording only: the service still refuses the upload of an account it does not grant.
        if let forced = forcedGrant {
            timeline.setGrant(forced)
            return
        }
        #endif
        guard let api, let userID else {
            timeline.setGrant(.unknown)
            SessionTimeline.keepGrant(.unknown, userID: nil)
            return
        }
        // The service's last answer for this account stands in until it answers again, so a launch is
        // recorded from its start.
        timeline.setGrant(SessionTimeline.keptGrant(userID: userID))
        asking = Task {
            for wait in [0, 5, 30, 120, 600] {
                do { try await Task.sleep(for: .seconds(wait)) } catch { return }
                guard let granted = try? await api.timelineGranted() else { continue }
                guard !Task.isCancelled else { return }
                let grant: SessionTimeline.Grant = granted ? .granted : .denied
                SessionTimeline.keepGrant(grant, userID: userID)
                timeline.setGrant(grant)
                return
            }
        }
    }

}

#if DEBUG
/// A development run's copy of each event that leaves, as one flat JSON line in the log (see `forcedGrant`).
private struct RigEcho: TelemetrySubmitting {
    let next: any TelemetrySubmitting
    private static let log = Logger(subsystem: "dev.cmux.mobile", category: "timeline")

    func submit(_ record: TelemetryRecord) {
        var row: [String: Any] = ["at_ms": (record.at.timeIntervalSince1970 * 1000).rounded()]
        for (key, field) in record.fields {
            switch field {
            case .code(let word): row[key] = word
            case .number(let number): row[key] = number
            case .flag(let flag): row[key] = flag
            case .histogram: break
            }
        }
        if let data = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]) {
            Self.log.info("timeline-event \(String(decoding: data, as: UTF8.self), privacy: .public)")
        }
        next.submit(record)
    }
}
#endif

/// The connectivity records the app already keeps (dials and their steps, probes, roams, hub binds and
/// channel recoveries, incidents) as timeline events. Only fixed words and numbers are read: a `text` field
/// (a Mac or team id, an error message) and the record's `detail` never are.
enum ConnectivityTimeline {
    static let codeKeys = ["phase", "state", "error_code", "reason_code", "transport", "path", "network", "cause"]
    static let numberKeys = ["attempt", "rtt_ms", "retry_in_ms", "steps", "sessions", "pages"]

    static let sink: ConnectivityTelemetry.Sink = { kept in
        guard SessionTimeline.shared.isOn else { return }
        let area: SessionTimeline.Area = switch kept.area {
        case .link: kept.name.hasPrefix("dial") ? .dial : .link
        case .hub, .phoneHost: .hub
        case .pairing, .cloudLink: .link
        case .network: .net
        }
        var codes: [String: TimelineWord] = ["outcome": .id(kept.outcome.rawValue)]
        var numbers: [String: Double] = [:]
        for key in codeKeys {
            if case .code(let word)? = kept.fields[key] { codes[key == "cause" ? "rule" : key] = .id(word) }
        }
        // A reason is text (it can name a host): classified, never kept.
        if case .text(let reason)? = kept.fields["reason"] { codes["reason"] = .reason(reason) }
        for key in numberKeys {
            if case .number(let number)? = kept.fields[key] { numbers[key == "steps" || key == "sessions" ? "count" : key] = number }
        }
        SessionTimeline.shared.emit(area, .id(kept.name), codes: codes, numbers: numbers)
        // A dial's or a roam's own steps (`ms_signal`, `ms_ice`, `ms_first_byte`, ...): one event each, so
        // "which step of the dial was slow" is a query, not a guess.
        for (key, value) in kept.fields where key.hasPrefix("ms_") {
            if case .number(let ms) = value {
                SessionTimeline.shared.emit(area, "step", codes: ["route": .id(String(key.dropFirst(3))), "phase": .id(kept.name)],
                                            numbers: ["ms": ms])
            }
        }
    }
}
