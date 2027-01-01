import AppKit
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextHomeEngine
import CmuxNextSettings
import CmuxNextWindowRules
import os

/// What a close of agent chat tabs does to their acpmux sessions (`app.closeAgentChat`,
/// design-propose dp-c1de3b0fe3). Keep (the default) does nothing: the session runs on with no tab
/// and its agent hibernates once idle, and the close never asks (Lawrence 2026-10-07: closes run at
/// once, the undo toast offers them back). End Session stops each closing chat's agent once its tab
/// is closed (`_acpmux/kill` without purge: the chat stays in Chats, and Reopen Closed or the next
/// message resumes it); a working agent asks first while `app.warnBeforeClosingAgentSession` is on.
/// Ask Each Time asks a person Keep Running or End Session for every chat close, idle chats too;
/// Keep Running is the default button, so a reflexive Return never stops work (the council's one
/// reservation). Scripted closes (`cmux tab close`) never ask. The rule is Rust's (cmux-window-rules
/// `close::chat_close`). Only chats of this Mac's acpmux end; another machine's chat runs on there.
@MainActor
enum AgentChatClose {
    /// One closing chat tab: the rule's facts and the session an end stops (nil: none this app can end).
    struct Chat: Equatable {
        var facts: WindowRules.ClosingChat
        var session: String?
    }

    static let keepID = "keep-running"
    static let endID = "end-session"
    static let rememberID = "remember-choice"

    /// The closing agent chat tabs among `tabs`. A new chat (no session yet), a Chief subagent and a
    /// chat another machine runs have no session to end here.
    static func chats(_ tabs: [TabModel], services: AppServices) -> [Chat] {
        guard let agentTabs = services.madeAgentTabs else { return [] }
        return tabs.compactMap { tab -> Chat? in
            let machine = agentTabs.daemonListing(tab)?.machineID
            guard agentTabs.isAgentTab(tab.id, machine: machine) else { return nil }
            let key = agentTabs.tabKey(of: tab), record = agentTabs.record(for: key)?.record
            let listedHere = agentTabs.daemon(for: key)?.isLocal ?? agentTabs.daemonListing(tab)?.isLocal ?? true
            let local = record.map { agentTabs.hostKind($0, listedHere: listedHere) == .local } ?? listedHere
            let session = local ? agentTabs.session(of: tab.id, machine: machine) : nil
            let working = StatusMapping.shared.isWorking(tabs: [tab]) || StatusMapping.shared.needsInput(tab)
            return Chat(facts: .init(session: session != nil, atWork: working, agent: record?.harness), session: session)
        }
    }

    /// The rule's answer for `chats` (its Swift mirror while the pinned FFI lacks the op).
    static func decision(_ chats: [Chat], setting: AgentChatCloseSession, warnAgent: Bool, user: Bool) -> WindowRules.ChatClose {
        guard !chats.isEmpty else { return .keep }
        let rule = WindowRules.ChatSessionClose(rawValue: setting.rawValue) ?? .keep
        return WindowRules().closeChatFailingClosed(chats.map(\.facts), setting: rule, warnAgent: warnAgent, user: user)
    }

    /// Runs `close` for `tabs` with the sessions to end once the tabs are closed (empty: none), at once
    /// or after the person answers the chat question; never after Cancel. `user` with a window: a
    /// person's close, the only one that asks.
    static func guarding(_ tabs: [TabModel], services: AppServices, window: NSWindow?, user: Bool,
                         close: @escaping @MainActor (_ end: [String]) -> Void) {
        let chats = chats(tabs, services: services)
        guard !chats.isEmpty else { return close([]) }
        let snapshot = services.settings?.snapshot
        let asking = user && window != nil
        let decided = decision(chats, setting: snapshot?.closeAgentChat ?? CmuxConfigSnapshot.closeAgentChatDefault,
                               warnAgent: snapshot?.warnBeforeClosingAgentSession ?? CmuxConfigSnapshot.warnBeforeClosingAgentSessionDefault,
                               user: asking)
        let sessions = chats.compactMap(\.session)
        guard let spec = spec(decided, closing: tabs, titles: TabTitleResolver(services: services)), let window else {
            return close(decided == .end ? sessions : [])
        }
        // A second close of tabs this question is already about (a double click on a close button) is the same close.
        let ids = Set(tabs.map(\.id))
        guard !ids.isSubset(of: questioned) else { return }
        questioned.formUnion(ids)
        CmuxDialogCenter.shared.present(spec, in: .window(window)) { answer in
            questioned.subtract(ids)
            switch Self.answer(answer, to: decided) {
            case .cancel: return
            case .keep(let remember):
                if remember { write(.keep, services.settings) }
                close([])
            case .end(let remember):
                if remember { write(.end, services.settings) }
                close(sessions)
            }
        }
    }

    /// The tabs whose chat question shows now.
    private(set) static var questioned: Set<String> = []

    enum Answer: Equatable {
        case keep(remember: Bool)
        case end(remember: Bool)
        case cancel
    }

    /// What the person's press means for `decided`'s question. "Remember my choice" writes only from the
    /// Ask question; the working-agent question's "Don't ask again" turns its warning off.
    static func answer(_ answer: CmuxDialogAnswer, to decided: WindowRules.ChatClose) -> Answer {
        let remember = answer.isOn(rememberID)
        switch answer.button {
        case keepID: return .keep(remember: remember)
        case endID: return .end(remember: remember)
        default: return .cancel
        }
    }

    /// The question `decided` asks, or nil to close at once.
    static func spec(_ decided: WindowRules.ChatClose, closing tabs: [TabModel], titles: TabTitleResolver) -> CmuxDialogSpec? {
        let title = tabs.count == 1 ? ConfirmationStrings.closeTitle(titles.title(tabs[0])) : ConfirmationStrings.closeTabsTitle(tabs.count)
        switch decided {
        case .keep, .end:
            return nil
        case let .choose(count, working, agent):
            let lead = working ? ConfirmationStrings.agentStillWorking(agent ?? ConfirmationStrings.theAgent) : nil
            return CmuxDialogSpec(title: title, lines: [lead, AgentChatCloseStrings.chooseBody(count)].compactMap { $0 },
                                  fields: [.check(id: rememberID, title: AgentChatCloseStrings.rememberChoice, on: false)],
                                  buttons: [.cancel(ConfirmationStrings.cancel),
                                            CmuxDialogButton(id: endID, title: AgentChatCloseStrings.endSession, role: .normal),
                                            CmuxDialogButton(id: keepID, title: AgentChatCloseStrings.keepRunning, role: .default)],
                                  identifier: "cmux.dialog.closeAgentChat")
        case let .confirmEnd(agent):
            return CmuxDialogSpec(title: title, lines: [ConfirmationStrings.agentStillWorking(agent ?? ConfirmationStrings.theAgent), AgentChatCloseStrings.endBody],
                                  buttons: [.cancel(ConfirmationStrings.cancel),
                                            CmuxDialogButton(id: keepID, title: AgentChatCloseStrings.keepRunning, role: .normal),
                                            CmuxDialogButton(id: endID, title: AgentChatCloseStrings.endSession, role: .destructive)],
                                  identifier: "cmux.dialog.closeAgentChat")
        }
    }

    /// Stops the agents of `sessions` on this Mac's acpmux, off the main actor's turn; a stop acpmux refuses is logged.
    static func end(_ sessions: [String], services: AppServices) {
        guard !sessions.isEmpty, let acpmux = QuitAgents.environment(services) else { return }
        Task { _ = await end(sessions, on: acpmux) } // task-owner: fire-and-forget; each stop is bounded by its deadline
    }

    /// Stops each of `sessions` (`_acpmux/kill`, purge false); the sessions acpmux ended.
    nonisolated static func end(_ sessions: [String], on acpmux: AcpmuxEnvironment) async -> [String] {
        var ended: [String] = []
        for session in sessions {
            do {
                try await acpmux.stopSession(id: session)
                ended.append(session)
            } catch {
                log.error("ending closed chat \(session, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            }
        }
        return ended
    }

    private static func write(_ choice: AgentChatCloseSession, _ settings: SettingsController?) {
        guard let settings, let descriptor = SettingsSchema.descriptor(for: CmuxConfigSnapshot.closeAgentChatPath) else { return }
        Task { @MainActor in // task-owner: one settings write the dialog's answer starts
            do { try await settings.setSetting(descriptor, to: .string(choice.rawValue), by: .user) } catch {
                log.error("close agent chat setting write failed: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private nonisolated static let log = Logger(subsystem: "com.cmuxterm.app.next", category: "app.close")
}

/// The chat close question's text (Resources/Handlers.xcstrings).
enum AgentChatCloseStrings {
    static var keepRunning: String {
        String(localized: "confirm.closeAgentChat.keepRunning", defaultValue: "Keep Running", table: "Handlers", bundle: .module.inAppLanguage)
    }

    static var endSession: String {
        String(localized: "confirm.closeAgentChat.endSession", defaultValue: "End Session", table: "Handlers", bundle: .module.inAppLanguage)
    }

    static var rememberChoice: String {
        String(localized: "confirm.closeAgentChat.remember", defaultValue: "Remember my choice", table: "Handlers", bundle: .module.inAppLanguage)
    }

    /// Ask Each Time's body: one chat, or several closing together.
    static func chooseBody(_ count: Int) -> String {
        count == 1
            ? String(localized: "confirm.closeAgentChat.body", defaultValue: "Its agent can keep running in the background, or end now. You can resume it from Chats.",
                     table: "Handlers", bundle: .module.inAppLanguage)
            : String(localized: "confirm.closeAgentChat.bodySeveral", defaultValue: "Their agents can keep running in the background, or end now. You can resume them from Chats.",
                     table: "Handlers", bundle: .module.inAppLanguage)
    }

    /// End Session's question for a working agent.
    static var endBody: String {
        String(localized: "confirm.closeAgentChat.endBody", defaultValue: "Ending the session stops its work. You can resume the chat from Chats.", table: "Handlers", bundle: .module.inAppLanguage)
    }
}
