public import CmuxNextActions

/// Which app panes a caller's masked capture (`cmux window|pane|tab screenshot` from an agent or a
/// script) shows: the pane of a local development app (`local/<name>`, loaded by `cmux ext dev`
/// from source on this Mac) that the same caller opened with `cmux app open`. Every other app pane
/// stays masked: a store, bundled or default app can show accounts, mail or Chief data through its
/// grants, so opening one never makes it visible to a capture.
///
/// The caller is the run's own claim (``ActionInvocation/callerAgentSession`` and the others),
/// which names who asks and grants nothing; the boundary is the app's source, the claim only keeps
/// one session's dev pane out of another's captures by default.
@MainActor
public struct AppPaneCaptureOwnership {
    private enum Owner: Hashable {
        case agent(String)
        case terminal(String)
        case app(String)
        case homeChat

        init?(_ invocation: ActionInvocation) {
            if let session = invocation.callerAgentSession, !session.isEmpty { self = .agent(session) }
            else if let terminal = invocation.callerTerminal, !terminal.isEmpty { self = .terminal(terminal) }
            else if let app = invocation.callerApp, !app.isEmpty { self = .app(app) }
            else if invocation.callerHomeChat { self = .homeChat }
            else { return nil }
        }
    }

    /// Why a masked capture leaves an app pane grey (`masked_app_panes[].why`).
    public enum Hidden: String, Sendable, Equatable {
        /// Not a local development app: its pane is always masked.
        case notDevApp = "not-dev-app"
        /// The run names no caller (no session, terminal or app), so it owns no pane.
        case noCaller = "no-caller"
        /// A local development app this caller has not opened (`cmux app open <id>` shows it).
        case notOpenedByCaller = "not-opened-by-caller"
    }

    private var opened: [Owner: Set<String>] = [:]

    public init() {}

    /// `invocation`'s caller opened app `appID` (`app.open`), whether its pane was new or already open.
    public mutating func claim(appID: String, for invocation: ActionInvocation) {
        guard let owner = Owner(invocation) else { return }
        opened[owner, default: []].insert(appID)
    }

    /// Why `invocation`'s masked capture covers app `app`'s pane; nil when it shows it.
    public func hidden(_ app: AppRecord?, from invocation: ActionInvocation) -> Hidden? {
        guard let app, app.source == .local else { return .notDevApp }
        guard let owner = Owner(invocation) else { return .noCaller }
        return opened[owner]?.contains(app.id) == true ? nil : .notOpenedByCaller
    }
}
