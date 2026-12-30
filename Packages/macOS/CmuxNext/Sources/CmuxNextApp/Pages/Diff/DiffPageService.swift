import CmuxNextFilePages; import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextCompat
import struct CmuxNextControl.LaunchIdentity
import CmuxNextDesign
import enum CmuxNextDaemon.DaemonError
import typealias CmuxNextDaemon.SurfaceID
import class CmuxNextDaemon.TabModel
import CmuxNextDaemonService
import CmuxNextDiff
import CmuxNextIcons
import CmuxNextPages
import CmuxNextSettings

extension InternalPageID {
    /// The diff viewer (diff-host.md Q4: a pane tab in the workspace).
    nonisolated static let diff = InternalPageID(rawValue: "diff")
}

/// Owns the diff viewer tabs: `cmux-page://cmux.diff/` pages, one per tab, each
/// with its own provider, grant and patch source (``DiffPageProvider``,
/// ``DiffSessionGrant``, ``DiffPatchSource``).
///
/// Entry point: ``open(folder:source:in:focus:)`` opens the tab of a folder's
/// repository (R89's open actions with the focused pane's folder, the cmux
/// picker with a chosen one). A folder in no repository throws, and the open
/// actions show the picker; no empty diff tab opens. A tab whose repository
/// is not ready shows the page's empty state, which lists recents, asks for a
/// folder (``DiffFolderChoosing``, the cmux picker) or takes a dropped one.
/// Every open records the repository in ``DiffRecents``.
final class DiffPageService: InternalPageProvider {
    private struct Tab {
        var repository: DiffRepository?
        var source: DiffOpenSource
        /// The chat turn its Last turn scope shows (D2), from the chat that opened it.
        var turn: DiffTurn?
        /// The chat that opened it last: Send to agent's (``DiffTabChat``).
        var chat: DiffTabChat?
        /// The chat's session host. A remote tab must retain this link for every page read.
        var gitLink: AgentPaneGitLink?
        var runtime: DiffPageRuntime?
        /// The daemon of the Cloud workspace's machine the repository is on (#25581); nil for this
        /// Mac and for a remote chat's tab. Its file opens in that machine's file tab.
        var machine: DaemonService?
        var page: PageWebView?
        var provider: DiffPageProvider?
        var host: DiffTabHost?
        /// The reopen on a card's turn in flight (``retarget(_:to:source:)``), one at a time.
        var reopen: Task<Void, Never>?
        var creating = false
        var surface: SurfaceID?
        var completions: [Completion] = []
        var route: DiffTabRoute? // a chat patch's (its saved copy's id), or the one it came back on (#76283)
    }

    private struct Completion {
        var created: (@MainActor (SurfaceID) -> Void)?
        var failed: (@MainActor ((any Error)?) -> Void)?
    }

    // crash-allow: AppServices owns this service for the app's whole life (ViewerService's lazy page services), so it outlives it.
    private unowned let services: AppServices
    /// Made on the first tab (tests pass their own).
    private lazy var runtime = DiffPageRuntime(git: services.agentGit.local)
    private lazy var recentsStore = DiffRecents(url: DiffRecents.standardURL(launch: services.environment.launch))
    private(set) lazy var patchStore = DiffChatPatchStore(folder: DiffChatPatchStore.standardURL(recents: recentsStore.url)) // chat patches kept (#76283)
    /// Prefs (`diff.*` settings) and viewed marks (next to the recents), shared by every tab.
    private lazy var stores = DiffPageStores(prefs: SettingsDiffPrefs { [weak services] in services?.settings.map { SettingsDiffAccess($0) } },
                                             viewed: DiffViewedFiles(url: DiffViewedFiles.standardURL(recents: recentsStore.url)))
    /// The diff page draws at the display's full rate (120 Hz), as the agent pane does, not
    /// WebKit's default nearest 60 fps.
    static let engineOptions = PageEngineOptions(fullFrameRate: true)
    /// Every tab's Stage, Commit and Push (cx-ueuc8), through this Mac's agent git link.
    private lazy var diffGit: any DiffGitRunning = DiffAgentGit(link: services.agentGit.local, local: .live)
    /// The folder picker of `cmux.diff.chooseFolder`.
    var chooser: any DiffFolderChoosing = OpenPanelFolderChooser()
    private var tabs: [String: Tab] = [:]
    /// Send to agent's prompts (``DiffTabChat``) for a host without `diff.comments.send`.
    private let replies = AcpmuxReplySender()
    /// The diff tabs' open timeline (the instant-surfaces bench's `diff_right`).
    let timeline = DiffOpenTimeline()

    /// Precomputes the diff of the repository `folder` is in on this Mac (an agent's turn ended there).
    func warm(folder: String?) {
        if let folder, folder.hasPrefix("/") { runtime.warm(folder: URL(fileURLWithPath: folder, isDirectory: true), git: diffGit) }
    }
    /// Teardowns still closing sessions (tests wait on them).
    private(set) var closing: [Task<Void, Never>] = []

    /// Remote chats get a runtime whose status reads and grants are owned by their daemon.
    /// Local tabs keep the shared sidecar runtime.
    private func runtime(for link: AgentPaneGitLink) -> DiffPageRuntime {
        link.isLocal ? runtime : DiffPageRuntime(git: link)
    }

    /// A missing link for a remote or peer chat is a routing refusal, never a local fallback.
    func gitLink(for tab: TabModel?) -> AgentPaneGitLink? {
        guard let tab, tab.agentSession != nil else { return services.agentGit.local }
        guard services.locateTab(model: tab) != nil else { return nil }
        return services.machines.gitLink(for: tab, tabs: services.agentTabs, agentGit: services.agentGit)
    }
    private func remoteDaemon(for link: AgentPaneGitLink?) -> DaemonService? { link.flatMap { $0.isLocal ? nil : services.machines.daemon(machine: $0.machineID).flatMap { $0.isLocal ? nil : $0 } } }

    init(services: AppServices, runtime: DiffPageRuntime? = nil, recents: DiffRecents? = nil, stores: DiffPageStores? = nil) {
        self.services = services
        if let runtime { self.runtime = runtime }
        if let recents { recentsStore = recents }
        if let stores { self.stores = stores }
    }

    var page: InternalPageID { .diff }
    var title: String { DiffPageStrings.tabTitle }
    var symbol: String { "plusminus" }
    var icon: IconName? { .diffFile }
    var recents: DiffRecents { recentsStore }

    func title(for key: String) -> String { tabs[key]?.repository?.name ?? tabs[key]?.source.chatPatch?.title ?? tabs[key]?.route?.title ?? title }

    /// Opens a diff tab for the repository `folder` is in, comparing `source`
    /// first, after `pane`'s selected tab, or selects the tab of `pane`'s
    /// window that already shows it. A user run (`focus`) selects and focuses
    /// it. Throws ``DiffOpenFailure/notRepository`` and opens nothing when the
    /// folder is in no repository.
    /// A chat's open names its `turn` (D1, D2): the tab offers it as Last turn, and with `source`
    /// `.turn` (an edited-files card) opens on it, at its file. The chat is read before any await (a switch can't take the Send).
    @discardableResult
    func open(folder: URL, source: DiffOpenSource = .default, turn: DiffTurn? = nil, in pane: PaneController,
              focus: Bool, on machine: DaemonService? = nil,
              created: (@MainActor (SurfaceID) -> Void)? = nil,
              failed: (@MainActor ((any Error)?) -> Void)? = nil) async throws(DiffOpenFailure) -> String {
        let paneLink = machine.flatMap { $0.isLocal ? nil : services.agentGit.link(for: $0) }, session = pane.selectedTab?.agentSession?.session
        if let machine, let link = paneLink, readsOnPaneMachine(link, selected: pane.selectedTab) {
            // A Cloud workspace's folder (#25581): that machine's session host reads it.
            let repository: DiffRepository?
            do {
                repository = try await DiffPageRuntime.repository(at: folder, git: DiffAgentGit(link: link))
            } catch {
                guard error == .notConnected || error == .timedOut else { throw .notRepository }
                throw .unavailable(DiffPageStrings.machineOffline(machineName(machine)))
            }
            guard let repository else { throw .notRepository }
            return open(repository: repository, source: source, turn: turn, gitLink: link, runtime: runtime(for: link),
                        in: pane, focus: focus, on: machine, chat: DiffTabChat.of(session: session, on: link) { [replies, env = QuitAgents.environment(services)] in await replies.send(session: $0, text: $1, promptID: $2, environment: env) }, created: created, failed: failed)
        }
        guard let link = gitLink(for: pane.selectedTab) else { throw .notRepository }
        let tabRuntime = runtime(for: link)
        guard let repository = await tabRuntime.repository(at: folder) else { throw .notRepository }
        let chat = DiffTabChat.of(session: session, on: link) { [replies, env = QuitAgents.environment(services)] in await replies.send(session: $0, text: $1, promptID: $2, environment: env) }
        return open(repository: repository, source: source, turn: turn, gitLink: link, runtime: tabRuntime,
                    in: pane, focus: focus, chat: chat, created: created, failed: failed)
    }

    /// Whether an open from a pane on the machine of `link` reads there. A selected chat's diff
    /// reads where its session runs (``gitLink(for:)``, #26113), so it takes the pane's machine only
    /// when that is the same one: a chat this Mac runs, or one refused, never reads the pane's VM.
    func readsOnPaneMachine(_ link: AgentPaneGitLink, selected: TabModel?) -> Bool {
        guard let selected, selected.agentSession != nil else { return true }
        return gitLink(for: selected) === link
    }

    private func machineName(_ machine: DaemonService) -> String {
        services.machines.machineName(machine.machineID) ?? machine.machineID
    }

    /// ``open(folder:source:turn:in:focus:)`` once the repository is known. One tab per
    /// repository and scope in the window, as before; a turn open (``DiffOpenSource/reuses(root:source:for:)``) takes the
    /// window's tab of the repository in any scope and switches it to the turn.
    @discardableResult
    func open(repository: DiffRepository, source: DiffOpenSource = .default, turn: DiffTurn? = nil,
              gitLink: AgentPaneGitLink? = nil, runtime: DiffPageRuntime? = nil, in pane: PaneController,
              focus: Bool, on machine: DaemonService? = nil, chat: DiffTabChat? = nil, created: (@MainActor (SurfaceID) -> Void)? = nil,
              failed: (@MainActor ((any Error)?) -> Void)? = nil) -> String {
        let link = gitLink ?? services.agentGit.local
        // The recents are repositories of this Mac.
        if link.isLocal { record(repository, source: source) }
        let before = Set(tabs.keys)
        let key = show(in: pane, focus: focus,
                       Tab(repository: repository, source: source, turn: turn, chat: chat, gitLink: link,
                           runtime: runtime, machine: machine), created: created, failed: failed) {
            source.reuses(root: $0.repository?.root, source: $0.source, for: repository.root)
                && $0.gitLink === link && $0.machine?.machineID == machine?.machineID
        }
        // A tab already there takes the chat's turn: a card's reloads it on the turn and file; a
        // header's newer turn is what its Last turn shows from then on, with no reload.
        guard before.contains(key), let shown = tabs[key] else { return key }
        if let chat { tabs[key]?.chat = chat }
        switch source.change(shownTurn: shown.turn, turn) {
        case .keep: break
        case .newTurn:
            tabs[key]?.turn = turn
        case .reload:
            tabs[key]?.source = .turn
            tabs[key]?.turn = turn
            retarget(key, to: repository)
        }
        return key
    }

    /// Opens a tab beside `pane` that shows only a chat turn's own patch (``DiffChatPatch``): the
    /// changes the chat built from its tool calls, for a folder in no repository or a turn that wrote
    /// a file outside it, where no git source holds them (Leo, 2026-11-03: "just put it in a tab???").
    /// It reads no disk and no repository, so it shows the same for a chat on any machine. The
    /// window's chat patch tab, if any, shows the new patch instead of a second one opening.
    @discardableResult
    func open(chatPatch patch: DiffChatPatch, in pane: PaneController, focus: Bool, created: (@MainActor (SurfaceID) -> Void)? = nil,
              failed: (@MainActor ((any Error)?) -> Void)? = nil) -> String {
        let before = Set(tabs.keys)
        let key = show(in: pane, focus: focus, Tab(repository: nil, source: .chat(patch), route: .chatPatch(title: patch.title, saved: UUID().uuidString.lowercased())),
                       created: created, failed: failed) { $0.source.chatPatch != nil || $0.route?.isChatPatch == true }
        if !before.contains(key) || tabs[key]?.source.chatPatch != patch, let id = tabs[key]?.route?.savedPatch { patchStore.enqueue(patch, as: id) } // its route's copy
        guard before.contains(key), tabs[key]?.source.chatPatch != patch else { return key }
        tabs[key]?.source = .chat(patch)
        tabs[key]?.provider?.show(patch, from: tabs[key]?.runtime ?? runtime) { [weak page = tabs[key]?.page] in page?.reload() }
        return key
    }

    /// Shows a card's turn in tab `key`: a new grant, then the page loads again. Reopens run one
    /// at a time, the newest last, so two never retire the same grant. A tab whose view is not
    /// made yet reads the turn when it is.
    private func retarget(_ key: String, to repository: DiffRepository) {
        guard let provider = tabs[key]?.provider, let page = tabs[key]?.page else { return }
        let previous = tabs[key]?.reopen
        previous?.cancel()
        // task-owner: one reopen of this tab's repository, after the one before it; ends when the page reloads or a newer card takes over
        tabs[key]?.reopen = Task {
            await previous?.value
            guard !Task.isCancelled,
                  (try? await provider.open(folder: URL(fileURLWithPath: repository.root, isDirectory: true), source: .turn)) != nil,
                  !Task.isCancelled else { return }
            page.reload()
        }
    }

    /// The turn tab `key` shows in `repository` now.
    fileprivate func turn(for key: String, in repository: String) -> DiffTurn? {
        tabs[key].flatMap { $0.repository?.root == repository ? $0.turn : nil }
    }

    /// The tab opens as a store tab where the pane's daemon holds page tabs
    /// (page-tabs-v1), so it moves between panes and columns like any daemon
    /// tab (`created` gets its surface); else as an app-only tab.
    private func show(in pane: PaneController, focus: Bool, _ tab: Tab, created: (@MainActor (SurfaceID) -> Void)?,
                      failed: (@MainActor ((any Error)?) -> Void)?, matching: (Tab) -> Bool) -> String {
        let window = services.windowController(showing: pane)
        for candidate in window?.content?.panes.values.map({ $0 }) ?? [pane] {
            let keys = services.pages.tabIDs(in: candidate.paneKey) + candidate.pane.tabs.compactMap { services.pages.storeKey(of: $0.id) }
            if let shown = keys.first(where: { key in
                guard let tab = tabs[key], matching(tab) else { return false }
                // Promote an app-only fallback to a movable tab for a beside open.
                return created == nil || tab.creating || tab.surface != nil
            }) {
                if focus { reveal(shown, in: candidate) }
                if tabs[shown]?.creating == true {
                    tabs[shown]?.completions.append(Completion(created: created, failed: failed))
                } else if let surface = tabs[shown]?.surface { created?(surface) }
                return shown
            }
        }
        let key = LocalPageTab.makeKey(.diff)
        var tab = tab
        tab.creating = true
        tab.completions = [Completion(created: created, failed: failed)]
        tabs[key] = tab
        let requiresSurface = created != nil
        if let window,
           services.pages.openStoreTab(.diff, in: pane, window: window, focus: focus, key: key, created: { [weak self] surface in
               guard let self else { return }
               let completions = self.tabs[key]?.completions ?? []
               self.tabs[key]?.creating = false
               self.tabs[key]?.surface = surface
               self.tabs[key]?.completions = []
               for completion in completions { completion.created?(surface) }
           }, failed: { [weak self] error in
               guard let self else { return }
               let completions = self.tabs[key]?.completions ?? []
               self.tabs[key]?.creating = false
               self.tabs[key]?.completions = []
               for completion in completions { completion.failed?(error) }
           }, requiresSurface: requiresSurface) != nil { return key }
        tabs[key]?.creating = false
        if requiresSurface {
            if window == nil { failed?(DaemonError.notConnected) }
            tabClosed(key)
            return key
        }
        services.pages.open(.diff, in: pane.paneKey, of: pane.daemon.store, after: pane.stripModel.selectedID?.rawValue,
                            window: window, key: key)
        pane.apply(pane.snapshot())
        if focus { reveal(key, in: pane) }
        return key
    }

    private func reveal(_ key: String, in pane: PaneController) {
        pane.select(services.pages.stripID(showing: key, in: pane) ?? StripTabID(key))
        pane.focusContent()
    }

    private func record(_ repository: DiffRepository, source: DiffOpenSource) {
        let recents = recentsStore
        // task-owner: one ordered append to the recents file; DiffRecents chains its writes
        Task { await recents.record(repository, source: source) }
    }

    /// What tab `key` shows (page-tab-route-v1, ``DiffTabRoute/of(root:remote:chatPatch:saved:restored:)``, #76283).
    func route(for key: String) -> String? {
        tabs[key].flatMap { DiffTabRoute.of(root: $0.machine == nil ? $0.repository?.root : nil, remote: $0.gitLink.flatMap { $0.isLocal ? nil : $0.machineID }, chatPatch: $0.source.chatPatch, saved: $0.route?.savedPatch, restored: $0.route)?.encoded }
    }

    /// A store tab came back on `route` (Reopen Closed, relaunch): it shows what that names, read again with its view.
    func restore(_ route: String, for key: String) {
        guard tabs[key] == nil else { return }
        let restored = DiffTabRoute(route), link = restored?.machineID.flatMap { services.machines.daemon(machine: $0) }.flatMap { $0.isLocal ? nil : services.agentGit.link(for: $0) }
        tabs[key] = Tab(repository: restored?.repository(reachable: link != nil), source: .default, gitLink: link ?? services.agentGit.local,
                        runtime: runtime(for: link ?? services.agentGit.local), route: restored)
    }
    func title(forRoute route: String) -> String? { DiffTabRoute(route)?.title }

    /// The diff page of `key`, nil for any other tab or before its view exists.
    func pageView(_ key: String) -> PageWebView? { tabs[key]?.page }

    func provider(_ key: String) -> DiffPageProvider? { tabs[key]?.provider }

    // MARK: Tab host

    fileprivate func repository(at folder: URL, for key: String) async -> DiffRepository? {
        await (tabs[key]?.runtime ?? runtime).repository(at: folder)
    }

    /// The tab's turn goes with a grant of its own repository only.
    fileprivate func prepare(_ repository: DiffRepository, source: DiffOpenSource, for key: String) -> Task<DiffTabReady, any Error> {
        let turn = turn(for: key, in: repository.root)
        return (tabs[key]?.runtime ?? runtime).prepare(repository: repository,
                                                       source: turn == nil && source == .turn ? .default : source, turn: turn)
    }

    fileprivate func chooseFolder(start: URL?, for key: String) async -> URL? {
        var start = start
        if start == nil, let newest = await recentsStore.list().first {
            start = URL(fileURLWithPath: newest.path).deletingLastPathComponent()
        }
        return await chooser.chooseFolder(start: start, anchor: tabs[key]?.page?.window)
    }

    /// The tab `key` now shows `repository`: record it and retitle the tab.
    fileprivate func opened(_ repository: DiffRepository, source: DiffOpenSource, in key: String) {
        // The recents are repositories of this Mac.
        if tabs[key]?.gitLink?.isLocal != false { record(repository, source: source) }
        if tabs[key]?.repository?.root != repository.root { tabs[key]?.turn = nil }
        tabs[key]?.repository = repository
        tabs[key]?.source = source
        if let pane = services.paneController(showingTab: key) { pane.apply(pane.snapshot()) }
    }

    /// The page a file of the diff opens on in a tab (D4): its source in the code editor, at the
    /// line, so a web page (HTML, SVG) never renders and runs a repository's script there; a
    /// Markdown file its page, unless a line was asked for (the page has no lines); images, PDFs
    /// and media the browser tab's preview, which runs nothing.
    enum FilePage: Equatable {
        case editor
        case viewer
    }

    nonisolated static func filePage(for file: URL, line: Int?) -> FilePage {
        switch FilePageOpener.kind(for: file) {
        case .editor?: .editor
        case .markdown?: line == nil ? .viewer : .editor
        case nil: .viewer
        }
    }

    /// `cmux.diff.openFile` (D4): a file of tab `key`'s repository, checked by its provider.
    /// A tab opens where a page's file link opens (``LinkOpener``, from the diff tab's pane), on
    /// ``filePage(for:line:)``; the editor app goes through `file.open`, Finder through the reveal.
    /// False when nothing opened (the page then says so).
    func openFile(_ file: URL, line: Int?, target: DiffFileTarget, from key: String) -> Bool {
        guard let pane = services.linkOpener.source(tab: key) else { return false }
        // Remote/peer diff tabs fail closed when their remote daemon is unavailable; never fall through locally.
        if tabs[key]?.gitLink?.isLocal == false || tabs[key]?.machine != nil {
            guard target == .tab, let machine = tabs[key]?.machine ?? remoteDaemon(for: tabs[key]?.gitLink), !machine.isLocal else { return false }
            return services.linkOpener.openFile(file, on: machine, from: pane, at: line.map { FilePosition(line: $0) })
        }
        switch target {
        case .tab:
            let position = line.map { FilePosition(line: $0) }
            let page = Self.filePage(for: file, line: line)
            return services.linkOpener.open(from: pane) { pane, placed in
                switch page {
                case .editor:
                    pane.services.viewers.editorPages.open(file, in: pane, focus: placed == nil, userChose: true,
                                                           at: position, placed: placed)
                    return true
                case .viewer:
                    return pane.services.viewers.openFile(file, in: pane, markdown: FilePageKind.isMarkdown(file),
                                                          at: position, placed: placed)
                }
            }
        case .editor:
            return services.registry.openAgentFile(path: file.path, target: .editor, pane: pane.paneKey, machineID: pane.daemon.machineID)
        case .finder:
            NSWorkspace.shared.revealInBackground([file])
            return true
        }
    }

    // MARK: InternalPageProvider

    func makeView(for key: String, in window: WindowController?) -> NSView {
        // A store tab back without what it showed (#76283) shows the empty state saying why: recents, a folder chooser.
        var tab = tabs[key] ?? Tab(repository: nil, source: .default)
        let host = DiffTabHost(service: self, key: key)
        let tabRuntime = tab.runtime ?? runtime
        // A chat patch tab (``open(chatPatch:in:focus:created:failed:)``) needs no sidecar and no git.
        let (ready, lost) = tabRuntime.prepare(tab: tab.repository, source: tab.source, turn: tab.turn, restored: tab.route, patches: patchStore) { self.services.machines.machineName($0) ?? $0 }
        let chat = tab.route?.isChatPatch == true && lost == nil // a lost one takes a dropped folder like any empty tab
        let tabGit: (any DiffGitRunning)? = chat ? nil : tab.gitLink.map { DiffAgentGit(link: $0, local: .live) } ?? diffGit
        let provider = DiffPageProvider(ready: ready, sidecar: chat ? nil : tabRuntime.sidecar, languages: tabRuntime.languages, host: host,
                                        stores: stores, git: tabGit, machine: (tab.machine ?? remoteDaemon(for: tab.gitLink)).map { machineName($0) }, chatPatch: chat, lost: lost, onPullRequestOpened: { LinkRouter.shared.open($0) })
        let native = AppPageNativeProvider(services: services, page: .diff)
        // The page keeps its annotations of selected code until its send dock sends them (ViewerSendPageProvider).
        let send = services.agentTabs.paneShared.viewerAnnotations.map {
            ViewerSendPageProvider(services: services, relay: $0, namespace: "cmux.diff", key: key,
                                   scope: { [weak self] in self?.tabs[key]?.repository.map { .diff(root: $0.root) } },
                                   owner: { [weak self] in self?.tabs[key]?.chat.map { .session($0.session) } })
        }
        let routes = [PageRoute(prefix: "cmux.diff.", provider: provider), PageRoute(prefix: "cmux.app.", provider: native)]
            + (send.map { [PageRoute(prefix: "cmux.diff.send", provider: $0)] } ?? [])
        guard let page = PageWebView(descriptor: .diff, routes: routes, options: Self.engineOptions, surface: .diff,
                                     dynamicResources: DiffPatchSource { [weak provider] in provider?.ready }) else {
            ready?.cancel()
            return NSView()
        }
        native.anchor = { [weak page] in page }
        send?.window = { [weak page] in page?.window }
        provider.confirmRevert = { [weak page] prompt in await DiffPageService.confirmRevert(prompt, over: page) }
        page.fileDrop = provider.folderDrop { [weak page] in page?.reload() }
        provider.timeline = timeline
        provider.connect(chat: { [weak self] in self?.tabs[key]?.chat }, summarize: { [weak self] in self.flatMap { QuitAgents.environment($0.services)?.hunkSummaryCall } })
        provider.startPreopen()
        tab.page = page
        tab.provider = provider
        tab.host = host
        tabs[key] = tab
        return page
    }

    /// The Revert sheet over the tab (a cmux dialog, drawn natively so page script cannot answer
    /// it). Revert is destructive, so Return presses nothing; Escape cancels.
    static func confirmRevert(_ prompt: DiffRevertPrompt, over page: PageWebView?) async -> Bool {
        let spec = CmuxDialogSpec(title: prompt.title, lines: prompt.lines,
                                  buttons: [.cancel(), CmuxDialogButton(id: "revert", title: prompt.confirm, role: .destructive)],
                                  identifier: "cmux.dialog.diffRevert")
        let scope: CmuxDialogScope = page.map { .tab($0) } ?? .app
        return await CmuxDialogCenter.shared.present(spec, in: scope).button == "revert"
    }

    func tabClosed(_ key: String) {
        guard let tab = tabs.removeValue(forKey: key) else { return }
        for completion in tab.completions { completion.failed?(nil) }
        tab.reopen?.cancel()
        tab.page?.close()
        guard let provider = tab.provider else { return }
        let teardown = Task { await provider.close() }
        closing.append(teardown)
        // task-owner: drops the finished teardown from `closing`
        Task { [weak self] in
            await teardown.value
            self?.closing.removeAll { $0 == teardown }
        }
    }

    /// App quit: removes every tab's grant now (patches included). Sessions are
    /// not closed through the sidecar; the files they used go with the grant.
    func terminate() {
        for tab in tabs.values {
            tab.page?.close()
            tab.provider?.ready?.cancel()
        }
        tabs.removeAll()
        DiffPageRuntime.removeAllGrantsNow()
    }
}

/// One tab's ``DiffTabHosting``: the service, scoped to that tab.
final class DiffTabHost: DiffTabHosting {
    private weak var service: DiffPageService?
    private let key: String

    init(service: DiffPageService, key: String) {
        self.service = service
        self.key = key
    }

    func repository(at folder: URL) async -> DiffRepository? { await service?.repository(at: folder, for: key) }

    func prepare(_ repository: DiffRepository, source: DiffOpenSource) -> Task<DiffTabReady, any Error> {
        service?.prepare(repository, source: source, for: key)
            ?? Task { throw DiffTabFailure(title: repository.name, message: DiffPageStrings.unavailable) }
    }

    func recents() async -> JSONValue { await service?.recents.page() ?? ["items": .array([])] }
    func chooseFolder(start: URL?) async -> URL? { await service?.chooseFolder(start: start, for: key) }
    func opened(_ repository: DiffRepository, source: DiffOpenSource) { service?.opened(repository, source: source, in: key) }
    func openFile(_ file: URL, line: Int?, target: DiffFileTarget) -> Bool { service?.openFile(file, line: line, target: target, from: key) ?? false }
    func turn(for repository: String) -> DiffTurn? { service?.turn(for: key, in: repository) }
}

extension DiffRecents {
    /// Beside the build's daemon state, as SidebarSnapshotFile does (per-build isolation S5): never
    /// another build's tag folder.
    static func standardURL(launch: LaunchIdentity) -> URL { SidebarSnapshotFile.buildDirectory(launch: launch).appending(path: fileName) }
}
