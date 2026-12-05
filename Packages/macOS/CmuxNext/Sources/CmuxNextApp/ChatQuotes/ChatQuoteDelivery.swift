import AppKit
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextHome
import CmuxNextPages
import CmuxNextSettings
import CmuxNextWindowRules

/// Puts a viewer quote in its chat's composer as a card (viewer-comments-DESIGN.md), through the
/// design mode highlight's own paths, so both make the same card: the agent chat that opened the
/// file gets ``AgentPaneDesignSelection`` chips; else the Chief Home composer of `window` gets the
/// quote as a file through its intake (as a drop). Nothing is sent.
@MainActor
struct ChatQuoteDelivery {
    let services: AppServices

    func deliver(_ quote: ChatQuote, from window: NSWindow?) {
        let tabs = services.agentTabs
        let target = services.chatQuoteOpeners.target(for: quote.source) { tabs.existingView(tabs.resolve($0))?.model.hasHandshake == true }
        if case .agentTab(let key) = target, let view = tabs.existingView(tabs.resolve(key)) {
            AgentPaneDesignSelection(id: "quote-" + UUID().uuidString, name: quote.title, text: quote.markdown, png: nil).push(to: view)
            return
        }
        let window = window ?? services.windows.active?.window
        var home = HomeNativeTranscriptView.shown(in: window)
        if home?.canAttach != true, AppActions.showHome(services) { home = HomeNativeTranscriptView.shown(in: window) }
        guard let home, home.canAttach, let file = try? ChatQuoteFile(folder: Self.folder()).write(quote),
              home.attachFiles(paths: [file.path], via: .drop) == .accepted else {
            services.registry.refuse(RefusalStrings.homeQuoteNoHome)
            return
        }
    }

    /// Sends a viewer annotation (`{text, annotation?, where: {kind: "file", path, startLine?, endLine?}}`)
    /// that no live chat holds as a quote with its comment, the way Comment… sends one: the file's
    /// opener when it is live, else Chief. False for an annotation that names no file.
    func deliver(annotation: CmuxNextSettings.JSONValue) -> Bool {
        let place = annotation["where"]
        guard place?["kind"]?.stringValue == "file", let path = place?["path"]?.stringValue, !path.isEmpty,
              let text = annotation["text"]?.stringValue, !text.isEmpty else { return false }
        let start = place?["startLine"]?.intValue, end = place?["endLine"]?.intValue
        let lines = start.map { $0...max($0, end ?? $0) }
        deliver(ChatQuote(source: path, kind: .markdown, lines: lines, quoted: text,
                          comment: annotation["annotation"]?.stringValue ?? ""), from: nil)
        return true
    }

    /// The live chat page a viewer's new annotation goes to (``ViewerAnnotationRelay``), by the same
    /// opener a quote goes to, named by its session: a hidden chat page shows no session of its own.
    static func chat(for owner: ViewerAnnotationOwner, services: AppServices) -> (view: AgentPaneView, session: String?)? {
        let tabs = services.agentTabs
        switch owner {
        case .opener(let path, let viewer):
            let target = services.chatQuoteOpeners.target(for: path) { tabs.existingView(tabs.resolve($0))?.model.hasHandshake == true }
            if case .agentTab(let key) = target, let view = tabs.existingView(tabs.resolve(key)) { return (view, tabs.session(of: key)) }
            // No live opener (a shell's `cmux open` records none): the chat a person sent a message to last
            // (Lucas, 2026-12-05: "a chat that was last interacted with ... last user message"), in the
            // viewer's workspace first, then anywhere; else the agent chat focused last in that workspace.
            let pane = viewer.flatMap { services.locateTabOnAnyMachine($0)?.1 }
            let workspace = pane.flatMap { services.daemon(for: $0).store.workspace(containing: $0.handle) }
            if let chat = workspace.flatMap({ lastPromptedChat(services: services, in: [$0]) }) ?? lastPromptedChat(services: services) {
                return (chat.view, tabs.session(of: chat.tab.id))
            }
            guard let pane, let chat = services.workspaceAgentChat(near: pane), chat.view.model.hasHandshake else { return nil }
            return (chat.view, tabs.session(of: chat.tab.id))
        }
    }

    /// A new folder per quote under the temporary directory, so two quotes of one file never collide.
    private static func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("cmux-viewer-quotes", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    /// The live agent chat a person sent a message to last (``WindowRules/lastPrompted(_:prompt:)``); nil when
    /// none was. A chat tab reports no agent status, so the roster's last prompt per surface (terminals') is empty
    /// for it: its page's last sent prompt (``AgentPaneTransport/lastPromptSentMs``) counts too.
    static func lastPromptedChat(services: AppServices, in only: [WorkspaceModel]? = nil) -> (tab: TabModel, view: AgentPaneView)? {
        let tabs = services.agentTabs
        let prompts = services.daemon.store.agents.lastPromptBySurface
        let chats = (only ?? services.daemon.store.workspaces).flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).compactMap { tab -> (tab: TabModel, view: AgentPaneView)? in
            guard !tabs.isNewTabPage(tab.id), let view = tabs.existingView(tab.id), view.model.hasHandshake else { return nil }
            return (tab, view)
        }
        return WindowRules().lastPrompted(chats, prompt: { chat in
            [prompts[chat.tab.surface], chat.view.model.transport.lastPromptSentMs].compactMap(\.self).max()
        })
    }

}
