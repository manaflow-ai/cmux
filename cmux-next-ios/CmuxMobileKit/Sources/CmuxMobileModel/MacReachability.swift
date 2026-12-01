import Foundation
#if os(iOS)
import CmuxMobileLinkFFI
#endif

/// Why this phone's last try at a Mac failed, as far as the phone can tell (cmux#52200). Each
/// says how far the try got: the Mac never answered, or it answered and cmux on it did not.
public enum MacLinkFailure: Equatable, Sendable {
    /// The phone dialed (through the cmux service's relay or directly) and the Mac never answered.
    case hostUnreachable
    /// The link to the Mac opened, but cmux on it (its daemon) did not answer or sent no workspaces.
    case serviceDown
    /// The cmux service refused this account's session.
    case authRequired
    /// The Mac refused this iPhone.
    case notAllowed
    /// Tailscale only: the dial could not use the tailnet, and why.
    case tailscale(TailscaleProblem)
}

/// Why a Tailscale-only dial could not reach a Mac (PROTOCOL.md "Tailscale-only links").
public enum TailscaleProblem: Equatable, Sendable {
    /// The Tailscale app is off or not connected on this iPhone.
    case phoneOff
    /// Tailscale is not running on the Mac.
    case macOff
    /// The Mac is on the tailnet, but its address did not answer.
    case unreachable
    /// The Mac never answered the dial: an older cmux on it, or it is asleep.
    case noAnswer
    /// The cmux service does not relay the dial yet.
    case unsupported
}

/// What a Mac's own view says about it: the presence the cmux service reports, this phone's
/// link to it and the last failure, in one state with copy that says what to do next.
/// Leo, 2026-11-23: "Cosmic Gray appears offline on my iOS phone. I cannot access or revive the
/// computer from iOS. I need that to be recoverable."
public enum MacReachability: Equatable, Sendable {
    case connected
    case connecting
    /// Online, the link is not on it (another Mac is linked): Connect moves it here.
    case notConnected
    /// The service lists it online but has not heard its heartbeat for this long: overloaded,
    /// or its network is failing. The link is not up.
    case slow(quietSeconds: Int)
    /// The service says it is offline (its signaling socket closed); nothing dialed it since.
    case offline(lastSeenAt: Date?)
    /// This phone dialed it and it never answered. `listedOnline`: what the service said.
    case noAnswer(listedOnline: Bool, lastSeenAt: Date?)
    /// The Mac answered; cmux on it did not.
    case serviceDown
    case authRequired
    case notAllowed
    /// Tailscale only: the tailnet could not carry the dial.
    case tailscale(TailscaleProblem)
    /// This iPhone has no network: nothing about the Mac is known.
    case phoneOffline
    /// cmux on the Mac signed out of its account (the person's sign-out, a refused refresh, an
    /// expired session), so it serves no phone until someone signs in there (Leo, 2026-11-30).
    case signedOut

    /// `quietMs` as ``MacDevice/quietMs`` keeps it: only past the service's freshness bound
    /// (`FRESH_MS` in backend/src/team-hub.ts, 18 s), rounded down to 10 s.
    /// The rule is Rust's (`mac_reachability_late_quiet`); where Rust does not link, no age is kept.
    public static func lateQuiet(_ quietMs: Int?) -> Int? {
        #if os(iOS)
        macReachabilityLateQuiet(quietMs: quietMs.map(Int64.init)).map(Int.init)
        #else
        nil
        #endif
    }

    /// - `connection`: this phone's link (nil: not linked). `live`: false in mock mode, where
    ///   presence alone decides. `phoneOffline`: the device has no network.
    /// The rules are Rust's (`mac_reachability_resolve`). Where Rust does not link (the macOS
    /// and Linux package builds, which have no phone UI), presence alone decides, as in mock mode.
    public static func resolve(mac: MacDevice, connection: MacConnection?, failure: MacLinkFailure?,
                               live: Bool, phoneOffline: Bool = false) -> MacReachability {
        #if os(iOS)
        let state = macReachabilityResolve(input: MacReachabilityInput(
            isOnline: mac.listedOnline, quietMs: mac.quietMs.map(Int64.init), connection: connection.map(\.ffi),
            failure: failure.map(\.ffi), live: live, phoneOffline: phoneOffline, signedOut: mac.signedOut))
        return MacReachability(state, lastSeenAt: mac.lastSeenAt)
        #else
        return mac.isOnline ? .connected : .offline(lastSeenAt: mac.lastSeenAt)
        #endif
    }

    /// Whether the Mac's view offers Retry: every state the person can try again from.
    public var offersRetry: Bool { action == .retry }

    /// What the Mac's view offers the person in this state: Retry, or Sign In. Nil while it is
    /// connected, or on its way (the view keeps its cached rows and says nothing more).
    public var action: MacRecoveryAction? {
        #if os(iOS)
        macReachabilityAction(state: ffi).map(MacRecoveryAction.init)
        #else
        nil
        #endif
    }

    /// Tailscale only, this iPhone off its tailnet: the view leads with Open Tailscale, then Retry.
    public var opensTailscale: Bool {
        if case .tailscale(.phoneOff) = self { return true }
        return false
    }

    /// The SF Symbol of the state.
    public var symbol: String {
        switch self {
        case .connected: "checkmark.circle"
        case .connecting, .notConnected: "link"
        case .slow: "tortoise"
        case .offline: "moon.zzz"
        case .noAnswer: "bolt.horizontal.circle"
        case .serviceDown: "exclamationmark.triangle"
        case .authRequired: "person.crop.circle.badge.exclamationmark"
        case .notAllowed: "hand.raised"
        case .phoneOffline: "wifi.slash"
        case .signedOut: "person.crop.circle.badge.xmark"
        case .tailscale: "network.slash"
        }
    }

    /// One short line beside the Mac's name ("Offline · Last seen 50m ago").
    public func statusText(now: Date) -> String {
        switch self {
        case .connected: "Online"
        case .connecting: "Connecting…"
        case .notConnected: "Online · Not connected"
        case .slow(let quiet): "Not responding · heard \(Self.span(quiet)) ago"
        case .offline(let seen): RelativeStamp(now: now).presence(isOnline: false, lastSeenAt: seen)
        case .noAnswer(let online, let seen):
            online ? "Online · Not responding" : RelativeStamp(now: now).presence(isOnline: false, lastSeenAt: seen)
        case .serviceDown: "Reached · cmux not answering"
        case .authRequired: "Signed out"
        case .notAllowed: "Didn't allow this iPhone"
        case .phoneOffline: "This iPhone is offline"
        case .signedOut: Self.signedOutStatus
        case .tailscale(.phoneOff): "Tailscale is off on this iPhone"
        case .tailscale(.macOff): "Tailscale is off on the Mac"
        case .tailscale(.unreachable): "Not reachable on your tailnet"
        case .tailscale(.noAnswer): "Mac needs a cmux update for Tailscale"
        case .tailscale(.unsupported): "Tailscale Only unavailable"
        }
    }

    public func title(macName: String) -> String {
        switch self {
        case .connected: "\(macName) is connected"
        case .connecting: "Connecting to \(macName)…"
        case .notConnected: "\(macName) isn't connected"
        case .slow: "\(macName) isn't responding"
        case .offline: "\(macName) is offline"
        // Listed online but not answering (frozen, overloaded, a half-open socket): the same words as
        // a Mac whose heartbeat went quiet. A Mac listed offline is offline.
        case .noAnswer(let online, _): online ? "\(macName) isn't responding" : "\(macName) is offline"
        case .serviceDown: "cmux on \(macName) isn't answering"
        case .authRequired: "Sign in again"
        case .notAllowed: "\(macName) didn't allow this iPhone"
        case .phoneOffline: "This iPhone is offline"
        case .signedOut: String(localized: "mobile.mac.signedOut.title", defaultValue: "\(macName) is signed out", bundle: .module)
        case .tailscale(.phoneOff): "Tailscale isn't connected"
        case .tailscale(.macOff): "Tailscale isn't running on \(macName)"
        case .tailscale(.unreachable): "\(macName) isn't reachable on your tailnet"
        case .tailscale(.noAnswer): "Update cmux on \(macName) for Tailscale Only"
        case .tailscale(.unsupported): "Tailscale Only isn't available yet"
        }
    }

    /// What happened, as far as the phone can tell, and what to do next.
    public func message(macName: String, now: Date) -> String {
        let seen: (Date?) -> String = { date in
            guard let date else { return "" }
            let stamp = RelativeStamp(now: now).presence(isOnline: false, lastSeenAt: date)
            return " " + stamp.prefix(1) + stamp.dropFirst() + "."
        }
        return switch self {
        case .connected: "Your sessions on \(macName) are live."
        case .connecting: "Your sessions on \(macName) stay open while this iPhone connects."
        case .notConnected: "Connect to this Mac to view its workspaces."
        case .slow(let quiet):
            "The cmux service hasn't heard from \(macName) for \(Self.span(quiet)). The Mac may be overloaded or its network failing. Retry, or check the Mac."
        case .offline(let date):
            "The cmux service lost touch with \(macName).\(seen(date)) Retry to try reaching it directly; if it doesn't answer, make sure the Mac is awake and cmux is open."
        case .noAnswer(true, _):
            "The cmux service lists \(macName) as online, but it isn't responding to this iPhone. It may be frozen, busy or overloaded. Retry, or quit and reopen cmux on the Mac."
        case .noAnswer(false, let date):
            "The cmux service lost touch with \(macName).\(seen(date)) The Mac may be asleep, or cmux on it may have quit. Make sure it's awake and cmux is open, then retry."
        case .serviceDown:
            "This iPhone reached \(macName), but cmux on it didn't respond. Your sessions stay on the Mac. Retry, or quit and reopen cmux on the Mac."
        case .authRequired: "The cmux service refused this iPhone's session. Sign in again to reach \(macName)."
        case .notAllowed: "Allow this iPhone on \(macName), then retry."
        case .phoneOffline: "Connect to Wi-Fi or cellular. \(macName) reconnects on its own when the network is back."
        case .signedOut: Self.signedOutMessage
        case .tailscale(.phoneOff):
            "Connect Tailscale to reach \(macName), or turn on Fall back to WireGuard in Settings."
        case .tailscale(.macOff):
            "Connect Tailscale on \(macName), then retry."
        case .tailscale(.unreachable):
            "Put this iPhone and \(macName) on the same tailnet and make sure the Mac is awake."
        case .tailscale(.noAnswer):
            "Update cmux on \(macName), then retry."
        case .tailscale(.unsupported):
            "Choose WireGuard in Settings → Transport for now."
        }
    }

    /// A few words for the page's subtitle while the Mac's view shows this state in full (the panel
    /// carries the last-seen time and what to do), so the header never truncates mid-sentence.
    public var shortStatus: String {
        switch self {
        case .connected: "Online"
        case .connecting: "Connecting…"
        case .notConnected: "Not connected"
        case .slow, .noAnswer(true, _): "Not responding"
        case .offline, .noAnswer(false, _): "Offline"
        case .serviceDown: "cmux not answering"
        case .authRequired: "Signed out"
        case .notAllowed: "Not allowed"
        case .phoneOffline: "iPhone offline"
        case .signedOut: String(localized: "mobile.mac.signedOut.short", defaultValue: "Signed out", bundle: .module)
        case .tailscale(.phoneOff): "Tailscale off"
        case .tailscale(.macOff): "Tailscale off on Mac"
        case .tailscale(.unreachable): "Not on tailnet"
        case .tailscale(.noAnswer): "Mac needs cmux update"
        case .tailscale(.unsupported): "Tailscale unavailable"
        }
    }

    /// The Mac's view when its app signed out (Leo, 2026-11-30): what happened and the one fix.
    public static var signedOutMessage: String {
        String(localized: "mobile.mac.signedOut.message", defaultValue: "This Mac is signed out of cmux. Sign in on the Mac.", bundle: .module)
    }

    static var signedOutStatus: String {
        String(localized: "mobile.mac.signedOut.status", defaultValue: "Signed out of cmux", bundle: .module)
    }

    /// "45 s", "3 min", "2 h".
    static func span(_ seconds: Int) -> String {
        #if os(iOS)
        macReachabilitySpan(seconds: Int64(seconds))
        #else
        "\(seconds) s"
        #endif
    }
}

/// The one thing a Mac's view offers when the phone can't use it.
public enum MacRecoveryAction: Equatable, Sendable {
    case retry
    case signIn
}

/// One Retry from a Mac's view, step by step, so the person sees how far it got (cmux#52200:
/// "A user must know whether a retry reached the host and what to do next").
public struct MacRecoveryAttempt: Equatable, Sendable {
    public enum Step: Int, CaseIterable, Comparable, Sendable {
        /// Asking the cmux service (the relay) for the Mac's presence.
        case service
        /// Dialing the Mac.
        case mac
        /// The link is up; cmux on the Mac sends its workspaces and sessions.
        case session

        public static func < (a: Step, b: Step) -> Bool { a.rawValue < b.rawValue }

        public func label(macName: String) -> String {
            switch self {
            case .service: "Reaching the cmux service"
            case .mac: "Reaching \(macName)"
            case .session: "Opening your sessions"
            }
        }
    }

    public enum Result: Equatable, Sendable {
        case connected
        /// Stopped at this step.
        case failed(Step)
    }

    /// What the link shows while the attempt runs, read by ``advanced(by:)``.
    public enum Observation: Equatable, Sendable {
        case dialing
        /// The link is up; the Mac's workspaces have not come yet.
        case linked
        /// The Mac's workspaces came over the link.
        case live
        case failed(MacLinkFailure)
        /// The dial ended with the Mac offline.
        case offline
    }

    public var step: Step
    public var result: Result?

    public init(step: Step = .service, result: Result? = nil) {
        self.step = step
        self.result = result
    }

    public var isRunning: Bool { result == nil }

    /// What the view offers beside the outcome: Retry once the attempt failed. Nil while it runs
    /// (its steps show how far it got, under a time bound: ``timedOut()``) or once it connected.
    public var action: MacRecoveryAction? {
        if case .failed = result { return .retry }
        return nil
    }

    /// One Retry over several Macs (All Macs): running while any runs, at the furthest step any
    /// reached; connected once one connected; else failed at the furthest step. Nil with none.
    public static func combined(_ attempts: [MacRecoveryAttempt]) -> MacRecoveryAttempt? {
        #if os(iOS)
        macRecoveryCombined(attempts: attempts.map(\.ffi)).map(MacRecoveryAttempt.init)
        #else
        attempts.first
        #endif
    }

    /// The attempt after the link showed `observation`, once the service step passed.
    public func advanced(by observation: Observation) -> MacRecoveryAttempt {
        #if os(iOS)
        MacRecoveryAttempt(macRecoveryAdvanced(attempt: ffi, observation: observation.ffi))
        #else
        self
        #endif
    }

    /// The attempt when its deadline passed with no result: failed where it stood.
    public func timedOut() -> MacRecoveryAttempt {
        guard isRunning else { return self }
        #if os(iOS)
        return MacRecoveryAttempt(macRecoveryTimedOut(attempt: ffi))
        #else
        return MacRecoveryAttempt(step: step, result: .failed(step))
        #endif
    }

    /// The line under the steps once the attempt ended: whether it reached the Mac.
    public func outcome(macName: String) -> String? {
        switch result {
        case nil: nil
        case .connected: "Connected. Your sessions are back."
        case .failed(.service): "Couldn't reach the cmux service. Check this iPhone's connection, then retry."
        case .failed(.mac): "Reached the cmux service, but not \(macName). Make sure it's awake and cmux is open, then retry."
        case .failed(.session): "Reached \(macName), but cmux on it isn't responding. Quit and reopen cmux on the Mac, then retry."
        }
    }
}

#if os(iOS)
// Rust's records (cmux-mobile-link-ffi `mac_reachability.rs`) and these Swift types, both ways.

extension MacLinkFailure {
    var ffi: MacLinkFailureKind {
        switch self {
        case .hostUnreachable: .hostUnreachable
        case .serviceDown: .serviceDown
        case .authRequired: .authRequired
        case .notAllowed: .notAllowed
        case .tailscale(let problem): .tailscale(problem: problem.ffi)
        }
    }
}

extension TailscaleProblem {
    init(_ failure: TailnetFailure) {
        self = switch failure {
        case .phoneOff: .phoneOff
        case .macOff: .macOff
        case .unreachable: .unreachable
        case .noAnswer: .noAnswer
        case .serviceTooOld: .unsupported
        }
    }

    var ffi: TailnetFailure {
        switch self {
        case .phoneOff: .phoneOff
        case .macOff: .macOff
        case .unreachable: .unreachable
        case .noAnswer: .noAnswer
        case .unsupported: .serviceTooOld
        }
    }
}

extension MacConnection {
    var ffi: MacLinkState {
        switch self {
        case .connecting: .connecting
        case .connected: .connected
        case .failed: .failed
        }
    }
}

extension MacReachability {
    init(_ state: MacReachabilityKind, lastSeenAt: Date?) {
        self = switch state {
        case .connected: .connected
        case .connecting: .connecting
        case .notConnected: .notConnected
        case .slow(let quiet): .slow(quietSeconds: Int(quiet))
        case .offline: .offline(lastSeenAt: lastSeenAt)
        case .noAnswer(let online): .noAnswer(listedOnline: online, lastSeenAt: lastSeenAt)
        case .serviceDown: .serviceDown
        case .authRequired: .authRequired
        case .notAllowed: .notAllowed
        case .tailscale(let problem): .tailscale(TailscaleProblem(problem))
        case .phoneOffline: .phoneOffline
        case .signedOut: .signedOut
        }
    }

    var ffi: MacReachabilityKind {
        switch self {
        case .connected: .connected
        case .connecting: .connecting
        case .notConnected: .notConnected
        case .slow(let quiet): .slow(quietSeconds: Int64(quiet))
        case .offline: .offline
        case .noAnswer(let online, _): .noAnswer(listedOnline: online)
        case .serviceDown: .serviceDown
        case .authRequired: .authRequired
        case .notAllowed: .notAllowed
        case .tailscale(let problem): .tailscale(problem: problem.ffi)
        case .phoneOffline: .phoneOffline
        case .signedOut: .signedOut
        }
    }
}

extension MacRecoveryAction {
    init(_ kind: MacRecoveryActionKind) {
        self = switch kind {
        case .retry: .retry
        case .signIn: .signIn
        }
    }
}

extension MacRecoveryAttempt.Step {
    init(_ step: MacRecoveryStep) {
        self = switch step {
        case .service: .service
        case .mac: .mac
        case .session: .session
        }
    }

    var ffi: MacRecoveryStep {
        switch self {
        case .service: .service
        case .mac: .mac
        case .session: .session
        }
    }
}

extension MacRecoveryAttempt {
    init(_ state: MacRecoveryAttemptState) {
        let result: Result? = switch state.result {
        case nil: nil
        case .connected: .connected
        case .failed(let step): .failed(Step(step))
        }
        self.init(step: Step(state.step), result: result)
    }

    var ffi: MacRecoveryAttemptState {
        let result: MacRecoveryResult? = switch self.result {
        case nil: nil
        case .connected: .connected
        case .failed(let step): .failed(step: step.ffi)
        }
        return MacRecoveryAttemptState(step: step.ffi, result: result)
    }
}

extension MacRecoveryAttempt.Observation {
    var ffi: MacRecoveryObservation {
        switch self {
        case .dialing: .dialing
        case .linked: .linked
        case .live: .live
        case .failed(let failure): .failed(failure: failure.ffi)
        case .offline: .offline
        }
    }
}
#endif
