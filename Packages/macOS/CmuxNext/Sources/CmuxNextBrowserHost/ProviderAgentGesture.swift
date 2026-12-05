public import CmuxNextBrowserAutomation

/// Which of an agent's input events are a user gesture on their tab. Its own type: the person's input no longer
/// pauses a lease (#74056 removed `ProviderUserInput`), and an agent's gesture still counts for the tab's downloads.
public enum ProviderAgentGesture {
    /// `automation.input` kinds that are a user gesture on their tab (each
    /// starts with a mouse down or a key press).
    public static let agentGestureKinds: Set<String> = ["click", "double_click", "right_click", "drag", "key", "type"]

    /// The tab an agent's input event is a user gesture on (for the tab's automatic downloads, as a person's is),
    /// nil for a move, a scroll or an event without a tab.
    public static func agentGestureTarget(of event: DriverJSON) -> String? {
        guard case .object(let fields) = event, case .string(let kind)? = fields["kind"], agentGestureKinds.contains(kind),
              case .string(let target)? = fields["target_id"] else { return nil }
        return target
    }
}
