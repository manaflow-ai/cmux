import CmuxNextAgentPane
import CmuxNextTabs

/// Whether each pane of an ``AgentTabStore`` is in an incognito window now, read as its model asks
/// (AgentPaneModel `sendIsIncognito`, which also gates the chat's kept copy and render seed).
@MainActor
final class AgentTabIncognito {
    /// Whether tab `key` is in an incognito window now (``AgentQuitFiles/isIncognito(_:in:)``); nil until wired.
    var isIncognito: (@MainActor (AgentTabKey) -> Bool)?

    /// Gives `model` its tab's window, read as it asks: not yet a tab's view in `store`, incognito.
    func wire(_ model: AgentPaneModel, in store: AgentTabStore) {
        model.sendIsIncognito = { [weak self, weak store, weak model] in
            guard let store, let model, let isIncognito = self?.isIncognito,
                  let key = store.views.first(where: { $0.1.model === model })?.0 else { return true }
            return isIncognito(store.resolvedKey(key))
        }
    }
}
