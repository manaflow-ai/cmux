import Foundation

/// Where a toast asked for goes: a card over the window, or only the toast log (``CmuxToastCenter/notices``).
/// The rule is `toast.route` in cmux-design-core (`cmux-tui/crates/cmux-design-core/src/toast/route.rs`).
public nonisolated struct CmuxToastRoute: Equatable, Sendable, Decodable {
    /// The toast shows as a card.
    public var shows: Bool
    /// Why it went to the log only: `background` (raised by an agent, a script or an event, nothing to do) or
    /// `quiet` (Quiet Toasts, a plain confirmation); nil when it shows.
    public var why: String?
}

extension CmuxToastCenter {
    private nonisolated struct RouteRequest: Encodable {
        let cause: String
        let quiet: Bool
        let hasRealAction: Bool
        let tone: String
        let working: Bool
        let untilClosed: Bool
        let keepsDuration: Bool
        let resolvesWorking: Bool
    }

    /// Where `toast`, raised by `cause`, goes (`toast.route`). `resolvesWorking`: a working toast with its id
    /// shows now, so this result turns the card the person watched into it.
    static func route(_ toast: CmuxToast, cause: CmuxToast.Cause, quiet: Bool, resolvesWorking: Bool) -> CmuxToastRoute {
        let request = RouteRequest(cause: cause.rawValue, quiet: quiet, hasRealAction: toast.hasRealAction,
                                   tone: toast.tone.rawValue, working: toast.working,
                                   untilClosed: toast.duration == CmuxToast.untilClosed,
                                   keepsDuration: toast.keepsDuration, resolvesWorking: resolvesWorking)
        let fallback = CmuxToastRoute(shows: cause == .person || toast.hasRealAction,
                                      why: cause == .person || toast.hasRealAction ? nil : "background")
        return DesignCore.value("toast.route", request, else: fallback)
    }
}
