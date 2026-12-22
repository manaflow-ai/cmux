#if os(iOS)
import CmuxMobileChief
import CmuxMobileDesign
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileSettings
import CmuxMobileVoice
import CmuxMobileWorkspaces
import SwiftUI

/// Voice's hands: what the shell can be asked for now, and each ``VoiceCommand`` done through the app's own
/// navigation. It holds no way to close, delete, send, stop, approve or change anything: `perform` takes only
/// the allowlist, and its calls are the app's open, show and scroll ones.
@MainActor
final class ShellVoiceNavigator: VoiceNavigating {
    private weak var shell: ShellModel?
    private let page: WorkspacePageOnScreen
    private let screen: @MainActor () -> VoiceScreen?

    init(shell: ShellModel, page: WorkspacePageOnScreen = .shared, screen: @escaping @MainActor () -> VoiceScreen? = { VoiceScreen() }) {
        self.shell = shell
        self.page = page
        self.screen = screen
    }

    private typealias Say = VoiceReply

    // MARK: What can be asked for

    func offers() -> VoiceOffers {
        guard let shell else { return VoiceOffers(commands: []) }
        var commands = Set(VoiceCommand.allCases).subtracting([.pick, .showHelp, .cancel, .end])
        if !shell.feedEnabled { commands.subtract([.showFeed, .filterFeed]) }
        // "Scroll to transport" in a conversation or a terminal looks for the words there; it does not leave for
        // the setting. A list beside it (a wide screen) still scrolls.
        if shell.tab == .chief || hasWords(shell) {
            commands.remove(.scrollToSetting)
            if shell.tab == .chief || screen()?.root.traitCollection.horizontalSizeClass != .regular { commands.remove(.scrollToWorkspace) }
        }
        let store = shell.store
        var named: [VoiceSlot: [VoiceNamed]] = [:]
        let macs = MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)
        let macNames = MacNameDisambiguation(macs)
        let macName = Dictionary(macs.map { ($0.id, macNames.displayName($0)) }, uniquingKeysWith: { first, _ in first })
        let workspaces = store.activeWorkspaces
        named[.workspace] = workspaces.map {
            VoiceNamed(id: $0.id, name: $0.title, detail: [Self.folder($0.directory), macName[$0.macID]].compactMap(\.self).joined(separator: " · "))
        }
        let here = showing?.source
        // An agent tab is also called by what it works on: "the refactor transport layer agent".
        let tasks = Dictionary((here?.workspace?.tabStubs ?? []).compactMap { tab in tab.agentTask.map { (tab.id, $0) } }, uniquingKeysWith: { first, _ in first })
        named[.tab] = here?.tabs.map { VoiceNamed(id: $0.id, name: $0.title, aliases: [tasks[$0.id]].compactMap(\.self), detail: tasks[$0.id]) } ?? []
        // Agents everywhere else, by the title and task the list keeps for its search.
        named[.othertab] = workspaces.filter { $0.id != here?.workspaceID }.flatMap { workspace in
            workspace.tabStubs.compactMap { tab in
                tab.agentTitle.map {
                    VoiceNamed(id: Self.place(workspace.id, tab.id), name: $0, aliases: [tab.agentTask].compactMap(\.self),
                               detail: [workspace.title, tab.agentTask].compactMap(\.self).joined(separator: " · "))
                }
            }
        }
        named[.subagent] = here?.subagentsOnScreen.map { VoiceNamed(id: $0.id, name: $0.name, aliases: [$0.task].compactMap(\.self), detail: $0.task) } ?? []
        named[.feedfilter] = FeedFilter.allCases.map { VoiceNamed(id: $0.rawValue, name: Self.name($0), aliases: Self.aliases($0)) }
        named[.kind] = (here?.offeredNewTabs ?? []).map(Self.named)
        named[.team] = store.teams.map { VoiceNamed(id: $0.id, name: $0.name) }
        named[.mac] = store.activeTeam.map { team in MacRoster(team.macs).visible.map { VoiceNamed(id: $0.id, name: macName[$0.id] ?? $0.name) } } ?? []
        named[.chief] = ChiefPlaces.conversations().map { VoiceNamed(id: $0.id, name: $0.title, detail: $0.preview.isEmpty ? nil : $0.preview) }
        named[.setting] = places(shell).map { VoiceNamed(id: $0.id, name: $0.title, aliases: Self.shortNames($0) + $0.keywords, detail: $0.page) }
        return VoiceOffers(commands: commands, named: named)
    }

    /// Settings' places. A row whose title is another's too ("Open New Pages") carries its page's name as well.
    private func places(_ shell: ShellModel) -> [SettingsPlace] {
        SettingsPlaces.all(store: shell.store, screenSharing: shell.screenSharing != nil, cloud: shell.live != nil)
    }

    /// "Privacy & Security" is also called by either half; its rows ("Privacy Policy") are not.
    private static func shortNames(_ place: SettingsPlace) -> [String] {
        let halves = place.title.components(separatedBy: " & ")
        return place.page == nil && halves.count > 1 ? halves : []
    }

    private static func named(_ kind: WorkspaceTabsSource.NewTab) -> VoiceNamed {
        switch kind {
        case .terminal: VoiceNamed(id: kind.rawValue, name: "Terminal", aliases: ["shell", "command line"])
        case .browser: VoiceNamed(id: kind.rawValue, name: "Browser", aliases: ["web page", "website", "browser tab"])
        case .agent: VoiceNamed(id: kind.rawValue, name: "Agent", aliases: ["agent chat", "chat", "claude", "codex"])
        }
    }

    private static func name(_ filter: FeedFilter) -> String {
        switch filter {
        case .all: "Everything"
        case .needsYou: "Needs you"
        case .finished: "Finished"
        case .errors: "Errors"
        }
    }

    private static func aliases(_ filter: FeedFilter) -> [String] {
        switch filter {
        case .all: ["whole feed", "all of feed"]
        case .needsYou: ["what needs me", "what needs you"]
        case .finished: ["finished agents", "what finished"]
        case .errors: ["failures", "what failed"]
        }
    }

    private static func folder(_ directory: String) -> String? {
        directory.split(separator: "/").last.map(String.init)
    }

    /// A tab with its workspace, as one id.
    private static func place(_ workspace: String, _ tab: String) -> String { workspace + "\n" + tab }

    private static func parts(_ place: String) -> (workspace: String, tab: String)? {
        let parts = place.split(separator: "\n", maxSplits: 1).map(String.init)
        return parts.count == 2 ? (parts[0], parts[1]) : nil
    }

    /// The workspace page on screen.
    private var showing: (source: WorkspaceTabsSource, id: String)? {
        guard let shell, shell.tab == .workspaces, let source = page.source,
              shell.workspacesPath.contains(where: { (shell.store.workspace(id: $0.id)?.id ?? $0.id) == source.workspaceID }) else { return nil }
        return (source, source.workspaceID)
    }

    /// The page on screen is a chat or a terminal, whose words can be found: not a web page, the grid or a panel.
    private func hasWords(_ shell: ShellModel) -> Bool {
        guard let source = showing?.source, !source.isGridShown, source.route == nil else { return false }
        return source.showsChat || source.activeTabID.flatMap { shell.terminalTabs.model(forTabID: $0) } != nil
    }

    // MARK: Doing it

    func perform(_ request: VoiceRequest) async -> VoiceResult {
        guard let shell else { return .unavailable(Say.notNow) }
        guard !NotificationRouter.shared.appLocked else { return .unavailable(Say.locked) }
        if let held = held(shell) { return held }
        switch request.command {
        case .scrollTop, .scrollBottom, .scrollMiddle, .scrollUp, .scrollDown, .scrollToText:
            return await scroll(request, shell)
        case .goBack: return await goBack(shell)
        case .hideSheet: return await screen()?.dismissSheet() == true ? .done(Say.closed) : .unavailable(Say.noSheet)
        default: break
        }
        // Everything else shows something of the app itself, under any sheet.
        while await screen()?.dismissSheet() == true {
            guard goesOn else { return .unavailable(Say.notNow) }
        }
        if let held = held(shell) { return held }
        if request.command != .showTeams, request.command != .hideTeams, shell.sidebar.isOpen { shell.sidebar.close() }
        return await show(request, shell)
    }

    /// Why the screen is the person's for now: voice neither answers a question nor puts one away, nor a page
    /// they have written on.
    private func held(_ shell: ShellModel) -> VoiceResult? {
        // The folder question has a window of its own.
        if shell.folderTrust != nil { return .unavailable(Say.question) }
        switch screen()?.cover {
        case .question: return .unavailable(Say.question)
        case .draft: return .unavailable(Say.draft)
        case .sheet, .some(.none), nil: return nil
        }
    }

    /// Whether a command may take its next step: false after new speech took over or the app locked.
    private var goesOn: Bool { !Task.isCancelled && !NotificationRouter.shared.appLocked }

    private func show(_ request: VoiceRequest, _ shell: ShellModel) async -> VoiceResult {
        switch request.command {
        case .showChief: return await show(.chief, shell, Say.chief)
        case .showWorkspaces: return await show(.workspaces, shell, Say.workspaces)
        case .showFeed: return shell.feedEnabled ? await show(.feed, shell, Say.feed) : .unavailable(Say.notHere)
        case .showSettings: return await show(.settings, shell, Say.settings)
        case .searchWorkspaces:
            await toList(shell)
            guard goesOn else { return .unavailable(Say.notNow) }
            shell.openWorkspacesSearch()
            return .done(Say.search)
        case .showNewTask:
            await toList(shell)
            guard goesOn else { return .unavailable(Say.notNow) }
            shell.creator.openComposer()
            return .done(Say.newTask)
        case .showTeams:
            shell.sidebar.open()
            return .done(Say.teams)
        case .hideTeams:
            shell.sidebar.close()
            return .done(Say.closed)
        case .switchTeam:
            guard let team = request.target else { return .unavailable(Say.notHere) }
            shell.switchTeam(to: team.id)
            await settled(shell)
            return .done(team.name)
        case .filterMac, .showAllMacs:
            guard let team = shell.store.activeTeam else { return .unavailable(Say.notHere) }
            await toList(shell)
            guard goesOn else { return .unavailable(Say.notNow) }
            withAnimation(CmuxMobileTheme.standard.motion.smooth.animation.unlessReduceMotion) {
                shell.macFilter.select(request.target.map { .mac($0.id) } ?? .all, in: team.id)
            }
            return .done(request.target?.name ?? Say.allMacs)
        case .openChief:
            guard let target = request.target, let conversation = ChiefPlaces.conversations().first(where: { $0.id == target.id })
            else { return .unavailable(Say.notHere) }
            _ = await show(.chief, shell, "")
            guard goesOn else { return .unavailable(Say.notNow) }
            shell.openInChief(conversation.route)
            await settled(shell)
            return .done(conversation.title)
        case .chiefInfo:
            if shell.tab != .chief { _ = await show(.chief, shell, "") }
            guard goesOn else { return .unavailable(Say.notNow) }
            guard let root = screen()?.root, ChiefPlaces.showInfo(under: root) else { return .unavailable(Say.notHere) }
            return .done(Say.info)
        case .chatColors:
            if shell.tab != .chief { _ = await show(.chief, shell, "") }
            guard goesOn else { return .unavailable(Say.notNow) }
            guard let root = screen()?.root, ChiefPlaces.showColors(under: root) else { return .unavailable(Say.notHere) }
            return .done(Say.colors)
        case .newMessage:
            _ = await show(.chief, shell, "")
            guard goesOn else { return .unavailable(Say.notNow) }
            return ChiefPlaces.openNewMessage() ? .done(Say.newMessage) : .unavailable(Say.notNow)
        case .filterFeed:
            guard shell.feedEnabled, let filter = request.target.flatMap({ FeedFilter(rawValue: $0.id) }) else { return .unavailable(Say.notHere) }
            _ = await show(.feed, shell, "")
            guard goesOn else { return .unavailable(Say.notNow) }
            FeedStore.shared.filter = filter
            return .done(Self.name(filter))
        case .openWorkspace, .openTabElsewhere, .showWorkingAgent, .latestUnread, .lastPrompt: return await open(request, shell)
        case .openSetting, .changeSetting, .scrollToSetting:
            guard let place = places(shell).first(where: { $0.id == request.target?.id }) else { return .unavailable(Say.notHere) }
            if shell.tab != .settings || shell.settingsPath != place.path { shell.navigate([.tab(.settings), .settings(place.path)]) }
            await settled(shell)
            guard goesOn else { return .unavailable(Say.notNow) }
            if place.page != nil { SettingsSpotlight.shared.show(place.id) }
            // Voice shows a setting and leaves it as it is: the person's own tap changes it.
            return .done(request.command == .changeSetting ? Say.tapToChange(place.title) : place.title)
        case .scrollToWorkspace:
            guard let target = request.target else { return .unavailable(Say.notHere) }
            await toList(shell)
            guard goesOn else { return .unavailable(Say.notNow) }
            shell.store.requestReveal(target.id)
            return .done(target.name)
        default: return await showInWorkspace(request, shell)
        }
    }

    /// A tab at its first page.
    private func show(_ tab: RootTab, _ shell: ShellModel, _ name: String) async -> VoiceResult {
        var steps: [ShellNavigationStep] = [.tab(tab)]
        switch tab {
        case .chief: if !shell.chiefPath.isEmpty { steps.append(.chief(NavigationPath())) }
        case .workspaces: if !shell.workspacesSplit, !shell.workspacesPath.isEmpty { steps.append(.workspaces([], rebuild: false)) }
        case .feed: if !shell.feedPath.isEmpty { steps.append(.feed([])) }
        case .settings: steps.append(.settings(ShellModel.settingsRoot(shell.settingsPath, split: shell.workspacesSplit)))
        case .search: break
        }
        shell.navigate(steps)
        await settled(shell)
        return .done(name)
    }

    /// The Workspaces list itself, a page over it closed.
    private func toList(_ shell: ShellModel) async { _ = await show(.workspaces, shell, "") }

    private func open(_ request: VoiceRequest, _ shell: ShellModel) async -> VoiceResult {
        let store = shell.store
        switch request.command {
        case .openWorkspace:
            guard let id = request.target?.id, let workspace = store.workspace(id: id) else { return .unavailable(Say.notHere) }
            return await open(workspace, tab: nil, shell) ? .done(workspace.title) : .unavailable(Say.notHere)
        case .openTabElsewhere:
            guard let target = request.target, let place = Self.parts(target.id), let workspace = store.workspace(id: place.workspace)
            else { return .unavailable(Say.notHere) }
            if let wanted = request.workspace, wanted.id != workspace.id {
                // The same name in the workspace that was said.
                guard let other = store.workspace(id: wanted.id), let tab = other.tabStubs.first(where: { $0.agentTitle == target.name })
                else { return .unavailable(Say.notHere) }
                return await open(other, tab: tab.id, shell) ? .done(target.name) : .unavailable(Say.notHere)
            }
            return await open(workspace, tab: place.tab, shell) ? .done(target.name) : .unavailable(Say.notHere)
        case .showWorkingAgent:
            let working = store.activeWorkspaces.flatMap { workspace in
                workspace.tabStubs.filter { $0.agentStatus == .working }.map { (workspace, $0) }
            }
            switch working.count {
            case 0: return .unavailable(Say.noneWorking)
            case 1: return await open(working[0].0, tab: working[0].1.id, shell) ? .done(working[0].1.agentTitle ?? working[0].0.title) : .unavailable(Say.notHere)
            default:
                return .choose(working.map { workspace, tab in
                    VoiceRequest(.openTabElsewhere, target: VoiceNamed(id: Self.place(workspace.id, tab.id), name: tab.agentTitle ?? workspace.title,
                                                                      detail: [workspace.title, tab.agentTask].compactMap(\.self).joined(separator: " · ")))
                })
            }
        default:
            guard let backend = shell.creator.backend as? any TabAttentionBackend else { return .unavailable(Say.notHere) }
            let macs = Array(Set(store.activeWorkspaces.map(\.macID))).sorted()
            let unread = request.command == .latestUnread
            guard let place = unread ? backend.latestUnreadTab(on: macs) : backend.lastPromptedTab(on: macs),
                  let workspace = store.workspace(id: place.workspaceID), await open(workspace, tab: place.tabID, shell)
            else { return .unavailable(unread ? Say.noUnread : Say.noPrompt) }
            return .done(workspace.title)
        }
    }

    /// `workspace`'s page, at `tab` when one is named, once it is on screen.
    private func open(_ workspace: Workspace, tab: String?, _ shell: ShellModel) async -> Bool {
        shell.showWorkspacePage(workspace, tabID: tab)
        await settled(shell)
        guard !Task.isCancelled else { return false }
        guard screen() != nil else { return true }
        return await page.page(of: shell.store.workspace(id: workspace.id)?.id ?? workspace.id) != nil
    }

    // MARK: In a workspace

    private func showInWorkspace(_ request: VoiceRequest, _ shell: ShellModel) async -> VoiceResult {
        guard let source = showing?.source else { return .unavailable(Say.openWorkspaceFirst) }
        let tabs = source.tabs
        let active = tabs.firstIndex { $0.id == source.activeTabID }
        func go(_ index: Int) -> VoiceResult {
            guard tabs.indices.contains(index), source.goTo(tab: tabs[index].id) else { return .unavailable(Say.noSuchTab) }
            return .done(tabs[index].title)
        }
        func open(_ panel: WorkspaceTabsSource.Panel, _ name: String) -> VoiceResult {
            guard source.showsChat else { return .unavailable(Say.openChatFirst) }
            return source.show(panel) ? .done(name) : .unavailable(Say.nothingThere)
        }
        let terminal = source.showsChat ? nil : source.activeTabID.flatMap { shell.terminalTabs.model(forTabID: $0) }
        switch request.command {
        case .openTab: return tabs.firstIndex { $0.id == request.target?.id }.map(go) ?? .unavailable(Say.noSuchTab)
        case .nextTab: return tabs.isEmpty ? .unavailable(Say.noSuchTab) : go(((active ?? -1) + 1) % tabs.count)
        case .previousTab: return tabs.isEmpty ? .unavailable(Say.noSuchTab) : go(((active ?? 0) - 1 + tabs.count) % tabs.count)
        case .tabNumber: return go((request.number ?? 0) - 1)
        case .lastTab: return go(tabs.count - 1)
        case .newTab:
            let kinds = source.offeredNewTabs
            guard !kinds.isEmpty else { return .unavailable(Say.noNewTab) }
            return .choose(kinds.map { VoiceRequest(.newTabOfKind, target: Self.named($0)) })
        case .newTabOfKind:
            guard let kind = request.target.flatMap({ WorkspaceTabsSource.NewTab(rawValue: $0.id) }), await source.openNewTab(kind)
            else { return .unavailable(Say.noNewTab) }
            return .done(Say.newTab(request.target?.name ?? ""))
        case .showTabGrid:
            source.showGrid(true)
            return .done(Say.tabs)
        case .hideTabGrid:
            source.showGrid(false)
            return .done(Say.closed)
        case .showAgentChats: return source.openAgentChats() ? .done(Say.agentChats) : .unavailable(Say.notHere)
        case .searchTabs:
            source.openTabSearch()
            return .done(Say.search)
        case .showChat: return source.show(chatFace: true) ? .done(Say.chat) : .unavailable(Say.notHere)
        case .showTerminal: return source.show(chatFace: false) ? .done(Say.terminal) : .unavailable(Say.notHere)
        case .chatChanges: return open(.changes, Say.changes)
        case .chatSession: return open(.session, Say.info)
        case .chatSubagents: return open(.subagents, Say.subagents)
        case .chatCheckpoints: return open(.checkpoints, Say.checkpoints)
        case .chatStatus: return open(.status, Say.status)
        case .chatCopy: return open(.copy, Say.copy)
        case .openSubagent:
            guard let target = request.target else { return .unavailable(Say.nothingThere) }
            return open(.subagent(target.id), target.name)
        case .connectedDevices:
            guard !source.showsChat, let id = source.activeTabID, shell.terminalTabs.showConnectedDevices(forTabID: id) else { return .unavailable(Say.notHere) }
            return .done(Say.devices)
        case .nextMatch, .previousMatch:
            let forward = request.command == .nextMatch
            if let terminal, terminal.canStepFind {
                terminal.findStep(forward: forward)
                return .done(Say.match)
            }
            return source.stepMatch(forward: forward) ? .done(Say.match) : .unavailable(Say.findFirst)
        case .nextTurn, .previousTurn:
            return source.stepTurn(forward: request.command == .nextTurn) ? .done(Say.turn) : .unavailable(Say.openChatFirst)
        case .browserFind: return source.findInPage() ? .done(Say.search) : .unavailable(Say.openPageFirst)
        case .chatEvents: return open(.events, Say.events)
        case .chatReplay: return open(.replay, Say.replay)
        case .chatFiles, .terminalFiles:
            if let terminal {
                terminal.showFilesAndLinks()
                return .done(Say.files)
            }
            return open(.files, Say.files)
        case .chatFind, .terminalFind:
            if let terminal {
                terminal.showFind()
                return .done(Say.search)
            }
            return open(.find, Say.search)
        case .chatTurns: return open(.turns, Say.turns)
        case .chatDisplay: return open(.display, Say.display)
        case .browserBack, .browserForward:
            return source.turnPage(forward: request.command == .browserForward) ? .done(Say.page) : .unavailable(Say.noPage)
        default: return .unavailable(Say.notHere)
        }
    }

    // MARK: Scrolling and leaving

    private func scroll(_ request: VoiceRequest, _ shell: ShellModel) async -> VoiceResult {
        guard let screen = screen() else { return .unavailable(Say.notNow) }
        let covered = screen.cover != .none
        let source = covered || showing?.source.isGridShown == true || showing?.source.route != nil ? nil : showing?.source
        let terminal = source?.showsChat == false ? source?.activeTabID.flatMap { shell.terminalTabs.model(forTabID: $0) } : nil
        if request.command == .scrollToText {
            guard let words = request.text, !words.isEmpty else { return .unavailable(Say.notHere) }
            if let terminal {
                return await terminal.showFind(words) ? .done(Say.found(words)) : .unavailable(Say.notFound(words))
            }
            if await source?.find(words) == true { return .done(Say.found(words)) }
            if !covered, shell.tab == .chief, ChiefPlaces.show(words, under: screen.root) { return .done(Say.found(words)) }
            return .unavailable(Say.notFound(words))
        }
        if request.command == .scrollTop || request.command == .scrollBottom {
            let top = request.command == .scrollTop
            // A transcript holds more than its scroll view has laid out: its own jumps know where it ends.
            if source?.scrollChat(toTop: top) == true { return .done(top ? Say.top : Say.bottom) }
            if let terminal {
                if top { terminal.scrollToTop() } else { terminal.scrollToBottom() }
                return .done(top ? Say.top : Say.bottom)
            }
            if !covered, shell.tab == .chief, ChiefPlaces.scroll(under: screen.root, toNewest: !top) { return .done(top ? Say.top : Say.bottom) }
        }
        let (scroll, name): (VoiceScreen.Scroll, String) = switch request.command {
        case .scrollTop: (.top, Say.top)
        case .scrollBottom: (.bottom, Say.bottom)
        case .scrollMiddle: (.middle, Say.middle)
        case .scrollUp: (.up, Say.up)
        default: (.down, Say.down)
        }
        return switch screen.scroll(scroll) {
        case .moved: .done(name)
        case .atEnd: .unavailable(Say.atEnd)
        case .nothing: .unavailable(Say.nothingToScroll)
        }
    }

    private func goBack(_ shell: ShellModel) async -> VoiceResult {
        if shell.sidebar.isOpen {
            shell.sidebar.close()
            return .done(Say.back)
        }
        if await screen()?.dismissSheet() == true { return .done(Say.back) }
        if let source = showing?.source, source.isGridShown, source.route == nil {
            source.showGrid(false)
            return .done(Say.back)
        }
        guard screen()?.pop() == true else { return .unavailable(Say.noBack) }
        await settled(shell)
        return .done(Say.back)
    }

    /// The moves asked for are drawn and no push or pop runs, so what is named next is what is on screen.
    private func settled(_ shell: ShellModel) async {
        await shell.navigationEnded()
        screen()?.trackStacks()
        await withCheckedContinuation { done in NavigationTransitions.shared.afterTransitions { done.resume() } }
    }
}
#endif
