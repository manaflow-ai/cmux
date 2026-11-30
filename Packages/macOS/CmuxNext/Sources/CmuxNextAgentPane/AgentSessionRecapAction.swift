public import CmuxNextActions
import Foundation

/// Session Recap (`agentPane.toggleSessionRecap`, Leo 2026-11-29: "i feel like i shuold be able to disable session
/// recaps" / "while im in the chat itself"): a checkmark row in the chat menu, checked while the chat recaps, by its
/// own `session-recap` choice or, with none, Settings > Chats > Session Recap. A run sets the opposite on the chat:
/// the checkmark flips at once and the page's config write (`session/set_config_option`) confirms it; acpmux gates
/// the recap itself (claude_stdio `RECAP_OPTION`, hub/away_recap.rs).
@MainActor
public struct AgentSessionRecapAction {
    public static let id: ActionID = "agentPane.toggleSessionRecap"

    private let chat: @MainActor (ActionInvocation) -> AgentPaneView?
    private let quietChat: @MainActor (ActionInvocation?) -> AgentPaneView?
    private let globalDefault: @MainActor () -> Bool

    /// - Parameters:
    ///   - chat: The started chat a run acts on, else nil after refusing with why.
    ///   - quietChat: The chat the checkmark reads (nil invocation: the focused pane's), refusing nothing.
    ///   - globalDefault: Settings > Chats > Session Recap.
    public init(chat: @escaping @MainActor (ActionInvocation) -> AgentPaneView?,
                quietChat: @escaping @MainActor (ActionInvocation?) -> AgentPaneView?,
                globalDefault: @escaping @MainActor () -> Bool) {
        self.chat = chat
        self.quietChat = quietChat
        self.globalDefault = globalDefault
    }

    /// Whether `view`'s chat shows recaps; nil when its agent has no session recap.
    static func recaps(_ value: String?, globalDefault: Bool) -> Bool? {
        switch value {
        case "on": true
        case "off": false
        case .some: globalDefault
        case nil: nil
        }
    }

    public func bind(into registry: ActionRegistry) {
        let (chat, quietChat, globalDefault) = (chat, quietChat, globalDefault)
        let id = Self.id
        let target: @MainActor (ActionInvocation) -> (AgentPaneView, String, Bool)? = { invocation in
            guard let view = chat(invocation) else { return nil }
            guard let session = view.model.sessionId, let value = view.sessionRecap,
                  let on = Self.recaps(value, globalDefault: globalDefault()) else { return registry.refuse(.noRecap, id) }
            return (view, session, on)
        }
        registry.bindEffect(id, effect: { invocation in
            guard let (view, session, on) = target(invocation) else { return .done }
            let sessions = view.model.transport.sessions
            let next = on ? "off" : "on"
            sessions.setRecap(next, of: session)
            return .applied(ActionConfirmation(send: {
                do {
                    try await view.setConfigOption(AcpmuxPaneSessions.recapOption, value: next)
                    return nil
                } catch {
                    return ActionWorkFailure(refusal: .unavailable, reason: error.localizedDescription)
                }
            }, rollback: { _ in sessions.setRecap(value(of: on), of: session) }))
        })
        registry.gate(id) { _ = target($0) }
        let state: @MainActor (AgentPaneView?) -> Bool? = { view in
            view.flatMap { Self.recaps($0.sessionRecap, globalDefault: globalDefault()) }
        }
        ActionTargetTitles.setState(id, in: registry) { state(quietChat($0)) }
        ActionTargetTitles.setPaletteState(id, in: registry) { state(quietChat(nil)) ?? false }
    }
}

/// The explicit value that restores `on` after a failed write.
private func value(of on: Bool) -> String { on ? "on" : "off" }

extension AgentPaneView {
    /// The page's method for a chat menu table command (cmux-window-rules `chat::agent::tables`).
    public static func pageCommand(_ command: String) -> (@MainActor (AgentPaneView) -> Void)? {
        switch command {
        case "toggleDisplaySettings": { $0.toggleDisplaySettings() }
        case "replayConversation": { $0.replayConversation() }
        case "editProjectInstructions": { $0.editProjectInstructions() }
        case "addProjectFiles": { $0.addProjectFiles() }
        case "moveToFloatingChat": { $0.moveToFloatingChat() }
        case "toggleThreadMinimap": { $0.toggleThreadMinimap() }
        case "continueAfterError": { $0.continueAfterError() }
        default: nil
        }
    }
}
