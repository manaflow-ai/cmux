#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxNextAgentPane
public import CmuxNextControl
import CmuxNextPageContract

extension AgentPaneActAsMe {
    /// `debug.act_as_me {action}` (DEBUG and bench builds), for captures of the consent card: `ask` shows it as an
    /// agent's refused send would (whatever was asked before), `close` takes it away, `state` (default) reads the
    /// grant. It grants nothing: only the card's Allow, by the person's own click, turns the grant on.
    public func debugMethod() -> ControlMethod {
        .mainActor("debug.act_as_me") { [weak self] call in
            guard let self else { return .value(.null) }
            switch call.params["action"]?.stringValue ?? "state" {
            case "ask":
                guard let ask else { return .value(["error": "the grant was not started (no consent card)"]) }
                ask()
                return .value(["shown": true])
            case "close":
                hideCard?()
                return .value(["shown": false])
            default:
                return .value(["on": .bool(isOn), "asked": .bool(asked)])
            }
        }
    }
}
#endif
