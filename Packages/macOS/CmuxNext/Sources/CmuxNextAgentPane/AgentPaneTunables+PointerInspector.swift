import Observation
import CmuxNextCompat
public import CmuxNextDesign
public import CmuxNextPages

nonisolated extension AgentPaneTunables {
    /// The cmux NEXT own-window UI pointer inspector. Leo asked for it
    /// (ask-5077a4ec48), so it ships on; Debug Settings can still turn it off.
    public static let pointerInspector = Tunable<Bool>.toggle(
        "agent.pointerInspector", PageTunables.section, "UI pointer inspector",
        help: "Point at cmux's own UI, its web pages (such as the agent chat) and its native tabs, panes and sidebar rows, to inspect them and attach the result to an agent composer. Costs nothing until a pick starts.",
        default: true, code: "AgentPaneTunables.pointerInspector")
}

extension AgentPaneTunables {
    /// Calls `off` each time ``pointerInspector`` is turned off, for as long as the app runs. Arm it
    /// once the tunables are active (Debug Settings activates them after the app's services are
    /// built): a read of an inactive store registers no Observation dependency, so a watch armed
    /// earlier never fires (#36058).
    @MainActor public static func whenPointerInspectorTurnsOff(_ off: @escaping @MainActor () -> Void) {
        // App-lifetime, so the registration is not held: a ``CancellableTracking`` calls back once per arming, where one
        // write could call a plain tracking's `onChange` twice and arm two.
        _ = CancellableTracking.track { _ = pointerInspector.value } onChange: {
            Task { @MainActor in
                if !pointerInspector.value { off() }
                whenPointerInspectorTurnsOff(off)
            }
        }
    }
}
