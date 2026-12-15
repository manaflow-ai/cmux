import Foundation

/// What the widget extension does at a refresh or a tap, kept here so the app's previews
/// and the extension take the same path.
public enum WidgetActionRunner {
    /// Renders a widget against the shared snapshot. Records the `cmux.ask` prompts that need
    /// an answer, and disables a widget whose script ran past its deadline.
    public static func render(spec: AgentWidgetSpec, family: AgentWidgetFamily, now: Date, store: WidgetStore) -> Result<WidgetNode, WidgetRunError> {
        let result = WidgetRuntime.render(spec, snapshot: store.snapshot(), context: WidgetRenderContext(family: family, now: now))
        switch result {
        case .success(let output):
            store.enqueue(asks: output.asks)
            return .success(output.tree)
        case .failure(.timedOut):
            var disabled = spec
            disabled.disabledReason = WidgetRunError.timedOut.localizedDescription
            store.save(disabled)
            return .failure(.timedOut)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// Runs a control's action and saves the state it leaves.
    @discardableResult
    public static func run(widgetID: String, action: String, value: String?, store: WidgetStore, family: AgentWidgetFamily = .medium) -> Result<WidgetValue, WidgetRunError> {
        guard var spec = store.spec(id: widgetID) else { return .failure(.script("The widget was deleted.")) }
        let result = WidgetRuntime.perform(action: action, value: value, spec: spec, snapshot: store.snapshot(), context: WidgetRenderContext(family: family))
        switch result {
        case .success(let state):
            spec.state = state
            spec.updatedAt = Date()
            store.save(spec)
        case .failure(.timedOut):
            spec.disabledReason = WidgetRunError.timedOut.localizedDescription
            store.save(spec)
        case .failure:
            break
        }
        return result
    }
}
