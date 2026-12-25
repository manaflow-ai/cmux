public import CmuxNextAgentPane
public import CmuxNextControl

extension AgentPaneExternalAttach {
    /// The control method (`cmux app call chat.composer.get '{}'`), for tests and probes. `focused`:
    /// the window's focused agent chat.
    public func controlMethods(focused: @escaping @MainActor () -> AgentPaneView?) -> [ControlMethod] {
        [.async("chat.composer.get") { @MainActor [weak self] _ in
            await self?.composerState(focused: focused()) ?? Self.noComposer
        }]
    }
}
