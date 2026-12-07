import AppKit
import CmuxNextActions
import CmuxNextSettings
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDiff
import CmuxNextHome
import Foundation

/// Design mode in browser panes (plans/cmux-next/design-mode-DESIGN.md): turns it on and off for a
/// tab (`toggleBrowserDesignMode`: the toolbar button, the palette, Ctrl-Opt-Cmd-D and the CLI all
/// run this one path). Added picks (a click, its comment, Return) wait on the page until the dock's
/// Send (or Command-Return), which sends them all to one target (Lucas, 2026-12-06): the chat the
/// routing picks, or the visible chat, terminal or Chief the dock's caret chose
/// (BrowserDesignModeController+Send.swift). A pick the chat lets go of (its annotation removed, or
/// sent) leaves the page, so the pins always match the chat.
///
/// Comment threads (cmuxterm-hq goals/all-surface-comments-round-trip.md): when the chat's session
/// host keeps them (`diff-comments-threads-v1`), Command-Return in a pick's bubble sends the pick to that
/// chat at once (``BrowserCommentThreads``: `diff.comments.save` as a browser comment, then
/// a threaded `diff.comments.send`), with no chip, and the pick's thread card on the page shows
/// "Sent", then the agent's reply; Resolve deletes it. Without the capability the chip path stays.
@MainActor
final class BrowserDesignModeController {
    weak var services: AppServices?
    private let script = BrowserDesignModeScript()
    let strings = BrowserDesignModeStrings()
    /// What each tab (by tab key) already sent, so a scroll or a repaint sends nothing.
    private var cards: [String: BrowserDesignModeCards] = [:]
    /// Measure over design mode (CMUX-2253); its Copy for Agent is a pick, so it arrives here as one.
    private let measure = BrowserMeasure()
    lazy var picks = BrowserPickAnnotations(relay: services?.agentTabs.paneShared.viewerAnnotations)
    /// The comment threads sent from picks, keyed by card id; each change is drawn on its pick's page.
    private lazy var threads: BrowserCommentThreads = {
        let threads = BrowserCommentThreads()
        threads.onChange = { [weak self, weak threads] id, thread in
            guard let pick = threads?.picks[id], let page = self?.services?.cache.existingBrowser(pick.tab)?.tab else { return }
            Task { [weak page] in await page?.setDesignModeThread(pick.selector, state: thread?.state.rawValue, reply: thread?.reply) }
        }
        return threads
    }()

    /// Per tab key: the targets the dock last got (by id), the routing's pick, and their JSON, so an
    /// unchanged list is not sent again.
    var sendTargets: [String: (byID: [String: PaneSendTarget], fallback: String, json: String)] = [:]
    /// The tab keys with a send running: another Send there waits for it, so a batch never goes twice.
    var sending: Set<String> = []

    init(services: AppServices) { self.services = services }

    /// Turns design mode on or off for the browser tab `key` (its entry `entry`).
    func toggle(_ entry: BrowserEntry, key: String) {
        let modes = entry.state.modes
        modes.designMode.toggle()
        let on = modes.designMode, tab = entry.tab
        cards[key] = on ? BrowserDesignModeCards() : nil
        if !on { sendTargets[key] = nil }
        if on { picks.follow(tab: key, numbers: { [weak tab] in let numbers = $0; Task { await tab?.setDesignModePinNumbers(numbers) } }, released: { [weak self] in self?.release($0) }) } else { picks.stop(tab: key) }
        _ = threads.offer(nil, on: key)
        Task { [weak self, state = entry.state] in
            guard on else { return await tab.disableDesignMode() }
            do {
                try await tab.enableDesignMode(self?.script ?? BrowserDesignModeScript())
                self?.offerSend(on: tab, key: key)
                self?.offerTargets(on: tab, key: key, force: true)
                guard let self, let target = threadTarget(near: key), let url = tab.state.url else { return }
                await threads.restore(url: url, tab: key, git: target.git, folder: target.folder, put: tab.restoreDesignModeThread)
            } catch {
                modes.designMode = false
                state.showNotice(self?.strings.couldNotStart ?? "")
            }
        }
    }

    /// A design mode message from `page` (`BrowserTabIntent.designMode`).
    func receive(_ message: Data, from page: any BrowserTab) {
        guard let services, let key = services.cache.key(of: page) else { return }
        if measure.handle(message, from: page, overDesignMode: cards[key] != nil, failed: { [weak self] in self?.notice(self?.strings.couldNotStart ?? "", key) }) { return }
        if BrowserDesignModeCards.isExitRequest(message) {
            if let entry = services.cache.existingBrowser(key), entry.state.modes.designMode { toggle(entry, key: key) }
            return
        }
        guard var tracker = cards[key], !page.completeDesignModeCapture(message) else { return }
        if let request = BrowserDesignModeCards.threadRequest(message) {
            return handle(request, tracker: tracker, page: page, key: key)
        }
        if let request = BrowserDesignModeCards.sendRequest(message) {
            switch request {
            case .targets: offerTargets(on: page, key: key, force: true)
            case .send(let target): send(unsent(tracker.all, page: page), to: target, page: page, key: key)
            }
            return
        }
        offerSend(on: page, key: key)
        offerTargets(on: page, key: key, force: false)
        let change = tracker.change(message, pageURL: page.state.url)
        cards[key] = tracker
        guard !change.cards.isEmpty || !change.removed.isEmpty else { return }
        // Picks wait on the page for Send; only a threaded pick removed on the page resolves its thread,
        // and a gallery variation pick goes to Home at once.
        for id in change.removed where threads.threads[id] != nil { resolveThread(id) }
        let shownHome = HomeNativeTranscriptView.shown(in: page.contentView.window).flatMap { $0.canAttach ? $0 : nil }
        for card in change.cards where threads.threads[card.id] == nil {
            if case .sendToHome(let text) = BrowserDesignModeDelivery(card, homeShown: shownHome != nil, agentChat: false) {
                services.registry.perform("home.sendMessage", invocation: ActionInvocation(arguments: ["text": .string(text)]))
            }
        }
    }

    /// The page selectors of card `ids` on tab `key` (the picks a send took, so only they leave the page).
    func selectors(of ids: [String], key: String) -> [String] {
        ids.compactMap { cards[key]?.selector(of: $0) }
    }

    /// The picks Send takes: not one that went out as a comment thread, nor a gallery variation that
    /// went to Home when it was picked.
    private func unsent(_ all: [BrowserDesignModeCard], page: any BrowserTab) -> [BrowserDesignModeCard] {
        let homeShown = HomeNativeTranscriptView.shown(in: page.contentView.window).map(\.canAttach) ?? false
        return all.filter { card in
            guard threads.threads[card.id] == nil else { return false }
            if case .sendToHome = BrowserDesignModeDelivery(card, homeShown: homeShown, agentChat: false) { return false }
            return true
        }
    }

    /// Takes the picks of card `ids` off their pages: a chat removed their chips, or sent them.
    /// A pick sent as a thread stays: its chip left because the thread holds it.
    func release(_ ids: [String]) {
        for id in ids where threads.threads[id] == nil {
            guard let (key, tracker) = cards.first(where: { $0.value.selector(of: id) != nil }), let selector = tracker.selector(of: id),
                  let page = services?.cache.existingBrowser(key)?.tab else { continue }
            Task { [weak page] in await page?.removeDesignModePick(selector) }
        }
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// `debug.design_mode {draft?, comment?, commit?}` (captures and tours): types `draft` into the
    /// open comment bubble of the tab in design mode, or `comment` and adds it, or adds what is typed
    /// (`commit: true`), through the runtime's own path. `ok` false when no tab is in design mode.
    static func debugDrive(_ params: [String: CmuxNextSettings.JSONValue], services: AppServices?) async -> CmuxNextSettings.JSONValue {
        let cards = services?.designMode.cards ?? [:]
        guard let page = services?.cache.browsers.first(where: { cards[$0.key] != nil })?.value.tab else { return ["ok": .bool(false)] }
        let commit = params["comment"] != nil || params["commit"]?.boolValue == true
        return ["ok": .bool(await page.driveDesignMode(draft: params["comment"]?.stringValue ?? params["draft"]?.stringValue, commit: commit))]
    }
    #endif

    /// Where Send writes each pick's text and crop for a terminal or Chief (they read files); the
    /// folders go at quit.
    nonisolated static let tempFiles = BrowserDesignModeTempFiles(
        root: FileManager.default.temporaryDirectory.appendingPathComponent("cmux-design-mode", isDirectory: true))

    /// The agent chat in the workspace of browser tab `key` whose pane was focused last, with its tab
    /// and the workspace that holds both.
    private func chat(near key: String) -> (view: AgentPaneView, tab: TabModel, workspace: WorkspaceModel)? {
        guard let services, let pane = browserPane(key), let chat = services.workspaceAgentChat(near: pane) else { return nil }
        return (chat.view, chat.tab, chat.workspace)
    }

    /// The pane that holds browser tab `key`, on whichever machine runs it.
    func browserPane(_ key: String) -> PaneModel? {
        services?.locateTabOnAnyMachine(key)?.1
    }
}

extension AppServices {
    /// The agent chat in the workspace of `pane` whose pane was focused last: its tab, view and the
    /// workspace that holds both. Design mode's picks and a terminal selection's comments go to it.
    func workspaceAgentChat(near pane: PaneModel) -> (tab: TabModel, view: AgentPaneView, workspace: WorkspaceModel)? {
        let store = daemon(for: pane).store
        guard let workspace = store.workspace(containing: pane.handle) else { return nil }
        let panes = workspace.screens.flatMap(\.panes).sorted { $0.focusedAt > $1.focusedAt }
        for candidate in panes {
            let selected = candidate.tabs.indices.contains(candidate.defaultTabIndex) ? [candidate.tabs[candidate.defaultTabIndex]] : []
            for tab in selected + candidate.tabs {
                if let view = agentTabs.existingView(tab.id), !agentTabs.isNewTabPage(tab.id) {
                    return (tab, view, workspace)
                }
            }
        }
        return nil
    }
}

// MARK: Comment threads

extension BrowserDesignModeController {
    /// Where a pick of browser tab `key` goes as a thread: the chat ``chat(near:)`` picks, when it
    /// has an acpmux session and its session host keeps comment threads (`diff-comments-threads-v1`),
    /// while Labs `labs.commentThreads` is on (off: the card sends a chip, as before).
    private func threadTarget(near key: String) -> (view: AgentPaneView, session: String, git: DiffAgentGit,
                                                     folder: String?)? {
        guard let services, services.settings?.snapshot.commentThreads == true, let (view, tab, workspace) = chat(near: key),
              let session = tab.agentSession?.session, !session.isEmpty,
              let link = services.viewers.diffPages.gitLink(for: tab), link.supportsDiffCommentThreads else { return nil }
        let folder = NewTerminalStart.folder(of: tab, services: services) ?? workspace.agentFolder
        return (view, session, DiffAgentGit(link: link), folder)
    }

    /// Tells the page of tab `key` whether Command-Return sends, when that changed.
    /// Home's composer takes picks while it is shown, so sending is only for the workspace's chat.
    private func offerSend(on page: any BrowserTab, key: String) {
        let available = HomeNativeTranscriptView.shown(in: page.contentView.window) == nil && threadTarget(near: key) != nil
        guard threads.offer(available, on: key) else { return }
        Task { [weak page] in await page?.setDesignModeSendAvailable(available) }
    }

    /// Command-Return on a pick (a real key in its bubble) sends it to the workspace's chat as a
    /// thread under a fresh opid; its chip, if any, leaves. Resolve on its card, or the pick removed,
    /// deletes the thread and takes the pick off the page.
    private func handle(_ request: BrowserDesignModeThreadRequest, tracker: BrowserDesignModeCards, page: any BrowserTab, key: String) {
        switch request {
        case .send(let selector):
            guard let card = tracker.card(at: selector), HomeNativeTranscriptView.shown(in: page.contentView.window) == nil,
                  threads.threads[card.id].map({ $0.state == .failed && $0.commentID == nil }) ?? true else { return }
            guard let target = threadTarget(near: key) else { return notice(strings.noAgentChat, key) }
            let pick = threads.hold(card.id, pick: BrowserCommentPick(tab: key, selector: selector))
            AgentPaneDesignSelection.remove(card.id, from: target.view)
            let comment = BrowserComment(card, url: page.state.url, title: page.state.title)
            Task { [weak self] in
                do {
                    try await self?.threads.send(comment, key: card.id, pick: pick, git: target.git,
                                                 folder: target.folder, acpSession: target.session, opid: "browser-comment-" + UUID().uuidString)
                } catch { self?.notice(self?.strings.sendFailed ?? "", key) }
            }
        case .resolve(let selector):
            guard let id = tracker.card(at: selector)?.id ?? threads.key(of: BrowserCommentPick(tab: key, selector: selector)) else { return }
            resolveThread(id)
        }
    }

    func notice(_ text: String, _ key: String) {
        services?.cache.existingBrowser(key)?.state.showNotice(text)
    }

    private func resolveThread(_ id: String) {
        let pick = threads.picks[id]
        Task { [weak self] in
            try? await self?.threads.resolve(id)
            guard let pick, let page = self?.services?.cache.existingBrowser(pick.tab)?.tab else { return }
            await page.removeDesignModePick(pick.selector)
        }
    }
}
