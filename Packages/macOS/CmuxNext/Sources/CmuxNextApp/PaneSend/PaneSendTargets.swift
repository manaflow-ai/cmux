import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation

/// Where a Send can go (Lucas, 2026-12-06: "by default we'll use our heuristic but we should allow the
/// user to send it to any visible pane on their workspace, and always chief too"): an agent chat, a
/// terminal (the text pasted, for the person to send), or Chief. The browser's annotate dock and the
/// markdown viewer's send dock both list these.
@MainActor
final class PaneSendTarget {
    enum Kind: String { case chat, terminal, chief }

    let id: String
    let kind: Kind
    let name: String
    weak var view: AgentPaneView?
    let session: String?
    let surface: SurfaceID?
    let daemon: DaemonService?

    init(id: String, kind: Kind, name: String, view: AgentPaneView? = nil, session: String? = nil,
         surface: SurfaceID? = nil, daemon: DaemonService? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.view = view
        self.session = session
        self.surface = surface
        self.daemon = daemon
    }

    var json: [String: Any] { ["id": id, "kind": kind.rawValue, "name": name] }
}

/// The targets a Send offers in one window, and the text delivery to a terminal or Chief.
@MainActor
struct PaneSendTargets {
    /// The id Chief has in every list.
    static let chief = "chief"

    let services: AppServices

    /// The panes shown in `window` (the one focused last first) other than tab `excluding`: each live
    /// agent chat and terminal, each by its tab's name as its strip and the sidebar name it (a chat by
    /// its chat, never `about:blank`). `routed`, the chat the routing picks, comes first when no shown
    /// pane is it; Chief is always last. The fallback is the pane the person used last (Lucas,
    /// 2026-12-06: "default should be last interacted with pane"): the shown pane focused last, else
    /// `routed`, else Chief.
    func list(in window: NSWindow?, excluding: String,
              routed: (view: AgentPaneView, session: String?)?) -> (targets: [PaneSendTarget], fallback: String) {
        let titles = TabTitleResolver(services: services)
        var list: [PaneSendTarget] = []
        if let controller = services.windows.controllers.first(where: { $0.window === window }),
           controller.state.page == nil, let content = controller.content {
            let shown = content.layoutModel.visiblePanes.compactMap { content.panes[$0] }
                .sorted { $0.pane.focusedAt > $1.pane.focusedAt }
            for pane in shown {
                guard let tab = pane.selectedTab, tab.id != excluding,
                      let target = Self.target(for: tab, in: pane, titles: titles) else { continue }
                list.append(target)
            }
        }
        var fallback = list.first?.id ?? Self.chief
        if let routed, !list.contains(where: { $0.view === routed.view }), let tab = tab(showing: routed.view) {
            let target = PaneSendTarget(id: "chat:" + tab.id, kind: .chat, name: titles.title(tab),
                                        view: routed.view, session: routed.session ?? tab.agentSession?.session)
            if list.isEmpty { fallback = target.id }
            list.insert(target, at: 0)
        }
        return (list + [chief()], fallback)
    }

    /// The list as the page reads it: `{targets: [{id, kind, name}], default}`.
    static func json(_ targets: [PaneSendTarget], fallback: String) -> String? {
        let body: [String: Any] = ["targets": targets.map(\.json), "default": fallback]
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    func chief() -> PaneSendTarget {
        PaneSendTarget(id: Self.chief, kind: .chief, name: "Chief")
    }

    /// Text to a terminal or to Chief's own conversation (sent). A terminal gets it as one line
    /// (``terminalLine(_:)``), pasted with Return not pressed, so the person sends it. False for a chat,
    /// a terminal that refused the paste, or no Chief conversation to take it.
    func deliverText(_ text: String, to target: PaneSendTarget) async -> Bool {
        switch target.kind {
        case .terminal:
            guard let surface = target.surface, let daemon = target.daemon else { return false }
            let line = Self.terminalLine(text)
            return await daemon.failure("send") { try await $0.send(surface, text: line, paste: true) } == nil
        case .chief:
            guard let chief = services.home.defaultChiefConversation, !chief.isEmpty else { return false }
            return services.registry.perform("home.sendMessage", invocation: ActionInvocation(
                arguments: ["text": .string(text), "conversation": .string(chief)]))
        case .chat:
            return false
        }
    }

    /// `text` on one line with no control characters (page text cannot end a terminal's paste), cut at 2000.
    static func oneLine(_ text: String) -> String {
        String(noControls(text).prefix(2000))
    }

    /// The longest line a terminal gets.
    static let maximumTerminalLine = 16 * 1024

    /// `text`'s lines as one line, joined by " · ", with no control characters: a new line pasted into a
    /// program that did not ask for bracketed paste runs what is before it, and the app cannot read that
    /// mode (cmux-window-rules `tabs_draft.rs`), so a terminal never gets one.
    static func terminalLine(_ text: String) -> String {
        let parts = text.split(whereSeparator: \.isNewline).map { noControls(String($0)).trimmingCharacters(in: .whitespaces) }
        return String(parts.filter { !$0.isEmpty }.joined(separator: " · ").prefix(maximumTerminalLine))
    }

    private static func noControls(_ text: String) -> String {
        text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
    }

    /// The target pane `pane`'s shown tab `tab` makes: a live agent chat or a live terminal; nil for any other tab.
    private static func target(for tab: TabModel, in pane: PaneController, titles: TabTitleResolver) -> PaneSendTarget? {
        switch pane.currentContent {
        case .agent(let view):
            guard view.model.hasHandshake, let session = tab.agentSession?.session, !session.isEmpty else { return nil }
            return PaneSendTarget(id: "chat:" + tab.id, kind: .chat, name: titles.title(tab), view: view, session: session)
        case .terminal:
            guard tab.kind == .pty else { return nil }
            return PaneSendTarget(id: "terminal:" + tab.id, kind: .terminal, name: titles.title(tab),
                                  surface: tab.surface, daemon: pane.daemon)
        default:
            return nil
        }
    }

    /// The local tab whose chat page is `view`.
    private func tab(showing view: AgentPaneView) -> TabModel? {
        let tabs = services.agentTabs
        return services.daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
            .first { tabs.existingView($0.id) === view }
    }
}
