import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextHome
import CmuxNextSettings
import Foundation

/// Where the dock's Send can go (Lucas, 2026-12-06: "by default we'll use our heuristic but we should
/// allow the user to send it to any visible pane on their workspace, and always chief too"): an agent
/// chat (its picks go into its composer as annotations and are sent as one message), a terminal (the
/// picks pasted as text, with their crops as files, for the person to send), or Chief.
@MainActor
final class BrowserSendTarget {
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

extension BrowserDesignModeController {
    /// The id Chief has in the dock's list.
    static let chiefTarget = "chief"

    /// Gives the dock of tab `key` its targets when they changed (or always, `force`): the routing's
    /// chat first when no visible pane shows it, then each visible pane's chat or terminal, Chief last.
    func offerTargets(on page: any BrowserTab, key: String, force: Bool) {
        let (targets, fallback) = targets(for: page, key: key)
        let body: [String: Any] = ["targets": targets.map(\.json), "default": fallback]
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return }
        let json = String(decoding: data, as: UTF8.self)
        if !force, sendTargets[key]?.json == json { return }
        sendTargets[key] = (Dictionary(targets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), fallback, json)
        Task { [weak page] in await page?.setDesignModeSendTargets(json) }
    }

    /// The targets for tab `key` and the id of the one the routing picks: the chat a person messaged
    /// last in the browser's workspace, else the workspace's last focused chat, else Chief (also when
    /// Chief's Home is shown in the browser's window).
    private func targets(for page: any BrowserTab, key: String) -> ([BrowserSendTarget], String) {
        guard let services else { return ([chief()], Self.chiefTarget) }
        let window = page.contentView.window
        // Each pane by its tab's name, as its strip and the sidebar name it (a chat by its chat, never `about:blank`).
        let titles = TabTitleResolver(services: services)
        var list: [BrowserSendTarget] = []
        if let controller = services.windows.controllers.first(where: { $0.window === window }),
           controller.state.page == nil, let content = controller.content {
            let shown = content.layoutModel.visiblePanes.compactMap { content.panes[$0] }
                .sorted { $0.pane.focusedAt > $1.pane.focusedAt }
            for pane in shown {
                guard let tab = pane.selectedTab, tab.id != key, let target = target(for: tab, in: pane, titles: titles) else { continue }
                list.append(target)
            }
        }
        var fallback = Self.chiefTarget
        if HomeNativeTranscriptView.shown(in: window) == nil, let pane = browserPane(key) {
            let workspace = services.daemon(for: pane).store.workspace(containing: pane.handle)
            let routed = ChatQuoteDelivery.lastPromptedChat(services: services, in: workspace.map { [$0] })
                ?? services.workspaceAgentChat(near: pane).map { (tab: $0.tab, view: $0.view) }
            if let (tab, view) = routed {
                let id = "chat:" + tab.id
                if !list.contains(where: { $0.id == id }) {
                    list.insert(BrowserSendTarget(id: id, kind: .chat, name: titles.title(tab), view: view,
                                                  session: tab.agentSession?.session), at: 0)
                }
                fallback = id
            }
        }
        return (list + [chief()], fallback)
    }

    private func chief() -> BrowserSendTarget {
        BrowserSendTarget(id: Self.chiefTarget, kind: .chief, name: "Chief")
    }

    /// The target pane `pane`'s shown tab `tab` makes: a live agent chat or a live terminal; nil for any other tab.
    private func target(for tab: TabModel, in pane: PaneController, titles: TabTitleResolver) -> BrowserSendTarget? {
        switch pane.currentContent {
        case .agent(let view):
            guard view.model.hasHandshake, let session = tab.agentSession?.session, !session.isEmpty else { return nil }
            return BrowserSendTarget(id: "chat:" + tab.id, kind: .chat, name: titles.title(tab), view: view, session: session)
        case .terminal:
            guard tab.kind == .pty else { return nil }
            return BrowserSendTarget(id: "terminal:" + tab.id, kind: .terminal, name: titles.title(tab),
                                     surface: tab.surface, daemon: pane.daemon)
        default:
            return nil
        }
    }

    /// Sends `cards` (every pick on the page, in pin order) to target `id` (nil: the default), then
    /// tells the page, which takes them off when they went.
    func send(_ cards: [BrowserDesignModeCard], to id: String?, page: any BrowserTab, key: String) {
        guard !cards.isEmpty else { return }
        offerTargets(on: page, key: key, force: false)
        let known = sendTargets[key]?.byID ?? [:]
        guard let target = id.flatMap({ known[$0] }) ?? sendTargets[key].flatMap({ known[$0.fallback] }) else {
            notice(strings.sendTargetFailed, key)
            return
        }
        Task { [weak self, weak page] in
            guard let self, let page else { return }
            let shot = await page.designModeSnapshot()
            var crops: [String: Data] = [:]
            if let shot {
                for card in cards {
                    crops[card.id] = await Task.detached(priority: .userInitiated) { card.crop(from: shot) }.value
                }
            }
            let ok = await deliver(cards, crops: crops, to: target, url: page.state.url, key: key)
            if !ok { notice(strings.sendTargetFailed, key) }
            await page.finishDesignModeSend(ok)
        }
    }

    private func deliver(_ cards: [BrowserDesignModeCard], crops: [String: Data], to target: BrowserSendTarget,
                         url: URL?, key: String) async -> Bool {
        switch target.kind {
        case .chat:
            // Every pick but the last goes into the chat's composer; the last one's send takes them all.
            guard target.view?.model.hasHandshake == true else { return false }
            for card in cards.dropLast() {
                guard picks.put(id: card.id, quote: card.quote, name: card.name, comment: card.comment, details: card.text,
                                selector: card.selector, url: url, png: crops[card.id], tab: key, session: target.session) else { return false }
            }
            guard let last = cards.last else { return false }
            return picks.send(id: last.id, quote: last.quote, name: last.name, comment: last.comment, details: last.text,
                              selector: last.selector, url: url, png: crops[last.id], tab: key, session: target.session,
                              with: cards.dropLast().map(\.id))
        case .terminal:
            guard let surface = target.surface, let daemon = target.daemon else { return false }
            let text = Self.plainText(cards, url: url, files: writeFiles(cards, crops: crops))
            return await daemon.failure("send") { try await $0.send(surface, text: text, paste: true) } == nil
        case .chief:
            let text = Self.plainText(cards, url: url, files: writeFiles(cards, crops: crops))
            services?.registry.perform("home.sendMessage", invocation: ActionInvocation(arguments: ["text": .string(text)]))
            return true
        }
    }

    /// Each card's text and crop as files (a terminal agent or Chief reads them); kept until quit.
    private func writeFiles(_ cards: [BrowserDesignModeCard], crops: [String: Data]) -> [String: [URL]] {
        let folder = Self.tempFiles.newFolder()
        var files: [String: [URL]] = [:]
        for card in cards {
            files[card.id] = (try? BrowserDesignModeCardFiles(folder: folder).write(card, png: crops[card.id])) ?? []
        }
        return files
    }

    /// The picks as text for a terminal or Chief: the page, then per pick its number, comment,
    /// selector and files. Control characters are dropped, so page text cannot end a terminal's paste.
    static func plainText(_ cards: [BrowserDesignModeCard], url: URL?, files: [String: [URL]]) -> String {
        var lines = ["Annotations on " + (url?.absoluteString ?? "this page") + ":"]
        for card in cards {
            let comment = card.comment.isEmpty ? (card.quote.isEmpty ? card.name : card.quote) : card.comment
            lines.append("\(card.number). " + oneLine(comment))
            if !card.selector.isEmpty { lines.append("   " + oneLine(card.selector)) }
            for file in files[card.id] ?? [] { lines.append("   " + file.path) }
        }
        return lines.joined(separator: "\n")
    }

    private static func oneLine(_ text: String) -> String {
        let kept = text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        return String(kept.prefix(2000))
    }
}
