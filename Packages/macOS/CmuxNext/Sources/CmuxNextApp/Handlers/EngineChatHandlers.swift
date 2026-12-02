import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextEngine
import Foundation

/// The native verbs on an agent chat, served by the engine (the chat is an engine thread): Rename
/// Agent Session, Mute Chat Notifications, Pin Chat and Move Chat to Machine. The chat is the
/// targeted (else the focused) agent tab's: the thread its page shows (``AgentPaneEngineLink``).
/// The engine keeps the data (title, pin, the `cmux.muted` tag), so the engine pane, the iPhone
/// and every other client see the same chat.
enum EngineChatHandlers {
    static let rename: ActionID = "agentChat.renameSession"
    static let mute: ActionID = "agentChat.toggleNotificationMute"
    static let pin: ActionID = "sidebar.chat.togglePin"
    static let move: ActionID = "agent.moveToMachine"

    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        registry.bindEffect(rename) { invocation in
            guard let thread = chat(invocation, context) else { return .refused(EngineChatStrings.notAChat) }
            guard let chats = EngineChats.shared else { return .refused(EngineChatStrings.noEngine) }
            guard let name = invocation["name"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
                _ = registry.ask(rename, invocation, ActionArgumentAsk(argument: "name", initialText: chats.row(thread)?.title))
                return .done
            }
            // action-wait-allow: the chat has its new name only once the agent engine answers
            return .waiting(.externalProcess) { await send(chats, EngineThreadCommand.rename(thread: thread, title: name)) }
        }
        bindToggle(mute, registry: registry, context: context, isOn: \.isMuted, titles: (EngineChatStrings.mute, EngineChatStrings.unmute)) {
            EngineThreadCommand.mute(thread: $0, $1)
        }
        bindToggle(pin, registry: registry, context: context, isOn: \.isPinned, titles: (EngineChatStrings.pin, EngineChatStrings.unpin)) {
            EngineThreadCommand.pin(thread: $0, $1)
        }
        registry.bindEffect(move) { invocation in
            guard let thread = chat(invocation, context) else { return .refused(EngineChatStrings.notAChat) }
            guard let chats = EngineChats.shared else { return .refused(EngineChatStrings.noEngine) }
            let wanted = invocation["machine"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            // action-wait-allow: the machines a chat can move to come from the agent engine (its SSH remotes and links)
            return .waiting(.externalProcess) { await moveChat(thread, to: wanted, chats: chats) }
        }
    }

    /// The engine thread the targeted (else focused) agent tab of this Mac shows now; nil for another
    /// tab, a page that shows no chat of this Mac, or a thread the engine does not list.
    @MainActor static func chat(_ invocation: ActionInvocation, _ context: AppActionContext) -> String? {
        let thread: String?
        if let target = invocation.target, target.kind == .sidebarItem {
            thread = target.id
        } else if let (tab, _) = context.daemonTab(invocation), let record = tab.agentSession,
                  record.host == context.services.agentTabs.localHost {
            thread = context.services.agentTabs.engineThread(of: tab.id)
        } else {
            thread = nil
        }
        guard let thread, EngineChats.shared?.row(thread) != nil else { return nil }
        return thread
    }

    /// A toggle on the chat's engine state: its title follows the state, and it is left out of the
    /// menus of tabs that are not chats.
    private static func bindToggle<Command: Encodable & Sendable>(
        _ id: ActionID, registry: ActionRegistry, context: AppActionContext, isOn: KeyPath<EngineThreadRow, Bool>,
        titles: (off: String, on: String), command: @escaping (String, Bool) -> Command
    ) {
        registry.bindEffect(id) { invocation in
            guard let thread = chat(invocation, context) else { return .refused(EngineChatStrings.notAChat) }
            guard let chats = EngineChats.shared else { return .refused(EngineChatStrings.noEngine) }
            let on = chats.row(thread)?[keyPath: isOn] ?? false
            // action-wait-allow: the engine keeps the chat's state; the title follows its next push
            return .waiting(.externalProcess) { await send(chats, command(thread, !on)) }
        }
        ActionTargetTitles.set(id, in: registry) { invocation in
            guard let thread = chat(invocation, context), let row = EngineChats.shared?.row(thread) else { return nil }
            return row[keyPath: isOn] ? titles.on : titles.off
        }
        ActionTargetVisibility.hide(id, in: registry) { invocation in
            invocation.target?.kind == .tab && chat(invocation, context) == nil
        }
    }

    @MainActor static func send(_ chats: EngineChats, _ command: some Encodable & Sendable) async -> ActionWorkFailure? {
        do {
            try await chats.dispatch(command)
            return nil
        } catch {
            return ActionWorkFailure(EngineChatStrings.failedAction(String(describing: error)))
        }
    }

    // MARK: - Move Chat to Machine

    private nonisolated struct ThreadPayload: Encodable, Sendable { let threadId: String }
    private nonisolated struct StartPayload: Encodable, Sendable {
        let threadId: String
        let environmentId: String
        let projectId: String?
    }
    private nonisolated struct Options: Decodable, Sendable {
        nonisolated struct Option: Decodable, Sendable {
            let environmentId: String
            let label: String
            let projectId: String?
            let reason: String?
        }
        let options: [Option]
    }

    /// Moves `thread` to the machine named `wanted` (a label or environment id) with the engine's
    /// thread handoff (`threadHandoff.options`, then `.start`). With no name, the only machine that
    /// can take it; else the refusal names them.
    @MainActor private static func moveChat(_ thread: String, to wanted: String?, chats: EngineChats) async -> ActionWorkFailure? {
        let options: [Options.Option]
        do {
            options = try await chats.call("threadHandoff.options", ThreadPayload(threadId: thread), as: Options.self).options
        } catch {
            return ActionWorkFailure(EngineChatStrings.failedAction(String(describing: error)))
        }
        let open = options.filter { $0.reason == nil }
        guard !options.isEmpty else { return ActionWorkFailure(EngineChatStrings.noMachine) }
        let chosen: Options.Option
        if let wanted, !wanted.isEmpty {
            guard let match = options.first(where: { $0.environmentId == wanted || $0.label.caseInsensitiveCompare(wanted) == .orderedSame }) else {
                return ActionWorkFailure(EngineChatStrings.unknownMachine(wanted, options.map(\.label)))
            }
            if let reason = match.reason { return ActionWorkFailure(EngineChatStrings.machineRefused(match.label, reason)) }
            chosen = match
        } else {
            guard open.count == 1, let only = open.first else {
                return ActionWorkFailure(open.isEmpty ? EngineChatStrings.noMachine : EngineChatStrings.chooseMachine(open.map(\.label)))
            }
            chosen = only
        }
        do {
            try await chats.call("threadHandoff.start", StartPayload(threadId: thread, environmentId: chosen.environmentId,
                                                                    projectId: chosen.projectId))
            return nil
        } catch {
            return ActionWorkFailure(EngineChatStrings.failedAction(String(describing: error)))
        }
    }
}
