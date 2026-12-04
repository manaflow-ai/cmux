import Foundation
import os

/// One app log line per event of every move (Move to Cloud, Bring Back Local, Move to Another Machine), whatever its end,
/// so a move's log says where its time went: `cloud move step: SESSION FROM->TO MS ms` as each step starts (the step it
/// leaves and that step's time), `cloud move phases: SESSION STEP k=ms ...` as a step's CLI answers (its own split), and
/// `cloud move end: SESSION live|failed MS ms after the CLI answered`, the time from the CLI's answer to what the chat
/// shows. Leo: "why was it taking 30+ seconds". Session ids are cut to 13 characters; no names, paths or reasons.
/// One per ``CloudPlaceFlows``, which owns it.
@MainActor
final class CloudMoveSpans {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.move")
    /// Each moving session's last event: what it was and when (ms on the flows' clock).
    private var last: [String: (name: String, at: UInt64)] = [:]
    /// When each moving session's running step last heard its CLI's answer (its `phases`).
    private var answered: [String: UInt64] = [:]

    /// Notes `event` (a ``CloudPlaceFlows`` report) of `session` at `now`.
    func note(_ session: String, _ event: [String: Any], at now: UInt64) {
        let id = String(session.prefix(13)), kind = event["event"] as? String ?? "?"
        switch kind {
        case "phases":
            answered[session] = now
            let split = (event["phases"] as? [String: Int] ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            Self.logger.info("cloud move phases: \(id, privacy: .public) \(event["step"] as? String ?? "", privacy: .public) \(split, privacy: .public)")
            return
        case "target":
            return
        default:
            break
        }
        let name = kind == "step" ? event["step"] as? String ?? "step" : kind
        let before = last[session]
        let took = before.map { now >= $0.at ? now - $0.at : 0 } ?? 0
        Self.logger.info("cloud move step: \(id, privacy: .public) \(before?.name ?? "-", privacy: .public)->\(name, privacy: .public) \(took) ms")
        last[session] = (name, now)
        if kind == "begin" { answered[session] = nil }
        guard kind == "live" || kind == "failed" else { return }
        if let at = answered.removeValue(forKey: session) {
            Self.logger.info("cloud move end: \(id, privacy: .public) \(kind, privacy: .public) \(now >= at ? now - at : 0) ms after the CLI answered")
        }
        last[session] = nil
    }
}
