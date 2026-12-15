import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextHome
import CmuxNextPages
import CmuxNextSettings
import Foundation

extension BrowserDesignModeController {
    /// Gives the dock of tab `key` its targets when they changed (or always, `force`): the routing's
    /// chat first when no visible pane shows it, then each visible pane's chat or terminal, Chief last.
    func offerTargets(on page: any BrowserTab, key: String, force: Bool) {
        let (targets, fallback) = targets(for: page, key: key)
        guard let json = PaneSendTargets.json(targets, fallback: fallback) else { return }
        if !force, sendTargets[key]?.json == json { return }
        sendTargets[key] = (Dictionary(targets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }), fallback, json)
        Task { [weak page] in await page?.setDesignModeSendTargets(json) }
    }

    /// The targets for tab `key` and the id of the one the routing picks: the chat a person messaged
    /// last in the browser's workspace, else the workspace's last focused chat, else Chief (also when
    /// Chief's Home is shown in the browser's window).
    private func targets(for page: any BrowserTab, key: String) -> ([PaneSendTarget], String) {
        guard let services else { return ([PaneSendTarget(id: PaneSendTargets.chief, kind: .chief, name: "Chief")], PaneSendTargets.chief) }
        let window = page.contentView.window
        var routed: (view: AgentPaneView, session: String?)?
        if HomeNativeTranscriptView.shown(in: window) == nil, let pane = browserPane(key) {
            let workspace = services.daemon(for: pane).store.workspace(containing: pane.handle)
            if let chat = ChatQuoteDelivery.lastPromptedChat(services: services, in: workspace.map { [$0] })
                ?? services.workspaceAgentChat(near: pane).map({ (tab: $0.tab, view: $0.view) }) {
                routed = (chat.view, chat.tab.agentSession?.session)
            }
        }
        return PaneSendTargets(services: services).list(in: window, excluding: key, routed: routed)
    }

    /// Sends `cards` (every pick on the page, in pin order) to target `id` (the pane the person picked;
    /// nil: the default), then tells the page, which takes them off when they went. A picked pane that is
    /// gone fails with the new list: the picks never go to a pane the person did not choose.
    func send(_ cards: [BrowserDesignModeCard], to id: String?, page: any BrowserTab, key: String) {
        guard !cards.isEmpty, !sending.contains(key) else { return }
        offerTargets(on: page, key: key, force: false)
        let known = sendTargets[key]?.byID ?? [:]
        let target: PaneSendTarget?
        if let id { target = known[id] } else { target = sendTargets[key].flatMap { known[$0.fallback] } }
        guard let target else {
            notice(strings.sendTargetFailed, key)
            offerTargets(on: page, key: key, force: true)
            Task { [weak page] in await page?.finishDesignModeSend(false, selectors: []) }
            return
        }
        sending.insert(key)
        Task { [weak self, weak page] in
            defer { self?.sending.remove(key) }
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
            // Only the picks sent leave the page: one added while this ran waits for the next Send.
            let sent = selectors(of: cards.map(\.id), key: key)
            await page.finishDesignModeSend(ok, selectors: sent)
        }
    }

    private func deliver(_ cards: [BrowserDesignModeCard], crops: [String: Data], to target: PaneSendTarget,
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
        case .terminal, .chief:
            guard let services else { return false }
            let text = Self.plainText(cards, url: url, files: writeFiles(cards, crops: crops))
            return await PaneSendTargets(services: services).deliverText(text, to: target)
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
        var lines = ["Annotations on " + PaneSendText.oneLine(url?.absoluteString ?? "this page") + ":"]
        for card in cards {
            let comment = card.comment.isEmpty ? (card.quote.isEmpty ? card.name : card.quote) : card.comment
            lines.append("\(card.number). " + PaneSendText.oneLine(comment))
            if !card.selector.isEmpty { lines.append("   " + PaneSendText.oneLine(card.selector)) }
            for file in files[card.id] ?? [] { lines.append("   " + PaneSendText.oneLine(file.path)) }
        }
        return lines.joined(separator: "\n")
    }
}
