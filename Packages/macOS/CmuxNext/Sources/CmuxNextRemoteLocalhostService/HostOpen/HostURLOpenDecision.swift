import CmuxNextBrowser
import Foundation

/// What the app does with a page a program on a host asks it to open: the Rust rule
/// (`browser_rules_linkroute_host_open`, cmux-tui/crates/cmux-browser-rules/src/host_open.rs).
/// Swift gives only facts the app itself holds; the request from the host names no computer.
struct HostURLOpenDecision: Equatable {
    enum Action: String {
        case open
        case hold
        case refuse
    }

    var action: Action
    /// `update`: the sender's daemon cannot forward loopback; the others only for the log.
    var reason: String

    /// The decision, or nil when the app's Rust library has no such op (an older library): the
    /// caller then opens nothing.
    static func decide(_ url: URL, attendedSecondsAgo: Double?, recentOpens: Int, forward: Bool) -> HostURLOpenDecision? {
        var request: [String: Any] = [
            "scheme": url.scheme ?? NSNull(),
            "host": url.host ?? NSNull(),
            "recentOpens": recentOpens,
            "forward": forward,
        ]
        if let attendedSecondsAgo {
            request["attendedSecondsAgo"] = attendedSecondsAgo
        }
        guard let reply = BrowserLinkRulesFFI.call("host_open", request) as? [String: Any],
              let action = (reply["action"] as? String).flatMap(Action.init(rawValue:)),
              let reason = reply["reason"] as? String else { return nil }
        return HostURLOpenDecision(action: action, reason: reason)
    }
}
