/// The right-click on a session the chat shows (the page's `session` menu part: a sub-session its agent
/// started, the session that started this chat, or (`sender`) another agent's message chip): Open on
/// Right opens it as the click does, and Go to Chat, when a tab in any workspace or window already shows
/// it, switches to that tab (Leo, ask-e9c4803262: "i feel like right split is fine on click by default
/// ... and you can riht click to go to it"). A tab that shows it beside the chat (in its pane or its
/// right column) is shown and focused; else it opens on the chat's right (``AgentSidePanes``). Allowed for
/// a session `chat.sideChat` may open (``AgentPaneSideChat/holds``), the chat's family
/// (``AgentPaneHeaderHooks/isFamily``), or a message's sender; never the chat itself, and not from a New Tab
/// page. Restored after abb740118e5b dropped its menu wiring with the acpmux transport.
enum AgentPaneOfferOpen {
    /// Open on Right: shows the tab beside the chat that shows `session`, else opens it on the chat's right.
    @MainActor static func open(_ session: String, sender: Bool = false, in model: AgentPaneModel) {
        guard let chat = model.sessionId, model.newTab == nil, let header = model.header,
              allows(session, sender: sender, chat: chat, header: header, in: model) else { return }
        if !header.showSession(session) { header.openSide(chat, session) }
    }

    /// Go to Chat: switches to the tab that shows `session` in whatever workspace or window
    /// (``AgentPaneHeaderHooks/jumpToSession``). Nil, and no menu row, when no tab shows it or Open on
    /// Right would be refused.
    @MainActor static func goTo(_ session: String, sender: Bool = false, in model: AgentPaneModel) -> (@MainActor () -> Void)? {
        guard let chat = model.sessionId, model.newTab == nil, let header = model.header,
              allows(session, sender: sender, chat: chat, header: header, in: model), header.hasTab(session) else { return nil }
        return { _ = header.jumpToSession(session) }
    }

    /// An engine page names only threads of this computer's engine (`engine/apps/web/src/cmux/contextMenuReport.ts`:
    /// a sidebar row, or the chat it shows), each one a chat this Mac opens in a tab, so any of them but the chat itself.
    @MainActor private static func allows(_ session: String, sender: Bool, chat: String, header: AgentPaneHeaderHooks, in model: AgentPaneModel) -> Bool {
        session != chat && (sender || model.host is EngineHost || AgentPaneSideChat.holds(session, chat: chat, in: model) || header.isFamily(session, chat))
    }
}
