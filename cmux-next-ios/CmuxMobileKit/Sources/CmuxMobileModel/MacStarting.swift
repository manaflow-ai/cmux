import Foundation

/// cmux on a Mac is still starting while this phone waits for its workspaces (the cold Mac app, T16).
///
/// The Mac app starts its phone host before its own cmux-tui daemon answers (a login launch with no window,
/// the first launch after a reboot), and the host tells a waiting phone each step as a `mac-starting` daemon
/// event (PROTOCOL.md "A Mac that is still starting"). The list says "Starting cmux on <Mac>…" for it and
/// keeps waiting instead of failing at its own deadline.
public struct MacStarting: Equatable, Sendable {
    public enum Step: String, Equatable, Sendable {
        /// The Mac app is connecting to its daemon (it may be starting it).
        case starting
        /// The daemon runs and restores the Mac's workspaces.
        case restoring
    }

    public var step: Step
    /// How long the Mac has waited for its daemon so far, when it said.
    public var waitedMs: Int?

    public init(step: Step, waitedMs: Int? = nil) {
        self.step = step
        self.waitedMs = waitedMs
    }

    /// The `mac-starting` event's fields (`{"event":"mac-starting","state":"restoring","waited_ms":N}`); nil for a
    /// state this phone does not know (a newer Mac's), which the list treats as an ordinary wait.
    public init?(state: String?, waitedMs: Int?) {
        guard let step = state.flatMap(Step.init(rawValue:)) else { return nil }
        self.init(step: step, waitedMs: waitedMs)
    }
}

extension AppStore {
    /// `macID` is starting cmux while this phone waits for its list (nil: it is not, or no longer).
    public func setMacStarting(_ starting: MacStarting?, macID: String) {
        guard macStarting[macID] != starting else { return }
        macStarting[macID] = starting
    }

    /// What the list says for `macID` while it waits: shown only while the list is not live and its link is
    /// connecting, so a note left from an earlier wait never shows over a failure or an offline Mac.
    public func macStartingNow(_ macID: String) -> MacStarting? {
        guard let starting = macStarting[macID] else { return nil }
        switch macDataPhase(macID) {
        case .loading, .cached(.connecting): return starting
        default: return nil
        }
    }
}
