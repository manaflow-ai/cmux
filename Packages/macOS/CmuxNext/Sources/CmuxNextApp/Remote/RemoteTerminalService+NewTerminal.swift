import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextMacScreen
import Foundation

extension RemoteTerminalService {
    /// The one resolver of every create without its own target (split, new tab, the New Tab page, New Chat): the
    /// computer and folder of `tab`, the focused tab of a pane homed on `home`.
    func origin(of tab: TabModel?, home: DaemonService) -> WorkOrigin {
        guard let tab, let ref = tab.remote else { return tab?.kind == .remoteTerminal ? .unknown : .home }
        guard tab.kind == .remoteTerminal || ref.kind == .conversation, ref.sessionID != home.identity?.sessionID else { return .home }
        let daemon = services.machines.daemon(session: ref.sessionID)
        if daemon === home { return .home }
        guard let machine = ConnectedMachine(daemon) else { return .notConnected(name: daemon == nil ? ref.sessionName : machineName(ref)) }
        let reported = services.cache.existingTerminal(tab.id)?.session.model.workingDirectory
        let folder = ref.kind == .terminal ? reported.flatMap(TabModel.path(reported:)) ?? machine.daemon.store.tab(terminal: ref.terminalID)?.cwd : nil
        return .machine(machine, name: machineName(ref), folder: folder)
    }
    /// The refusal of a new terminal on `daemon` while it is not connected, with the machine's name.
    func notConnected(_ daemon: DaemonService) -> String {
        daemon.isLocal ? MiscHandlerStrings.daemonOffline : RemoteStrings.notConnected(sessionName(of: daemon))
    }
    /// Opens a terminal on `tab`'s computer in `pane` (a split on `edge`, else a tab), in `cwd` else `tab`'s folder,
    /// typing `typing`. False when `tab` is on the pane's own computer; a computer not connected refuses (true).
    func openTerminal(besides tab: TabModel?, in pane: PaneModel, home: DaemonService, cwd: String?, edge: PaneEdge? = nil,
                      typing: String? = nil, finished: (@MainActor (SurfaceID?) -> Void)? = nil) -> Bool {
        switch origin(of: tab, home: home) {
        case .home:
            return false
        case .notConnected(let name): services.registry.refuse(RemoteStrings.notConnected(name))
        case .unknown: services.registry.refuse(RemoteStrings.computerUnknown)
        case .machine(let machine, _, let folder):
            if let edge, splitNow(on: machine, beside: pane, home: home, cwd: cwd ?? folder, edge: edge, typing: typing, finished: finished) { return true }
            if let failure = openTerminal(on: machine.daemon, in: pane, home: home, cwd: cwd ?? folder, splitting: edge.map(Self.direction),
                                          typing: typing, edge: edge, finished: finished) {
                services.registry.refuse(failure: failure)
            }
        }
        return true
    }
    /// Where a new chat beside `tab` runs (D3): here, or on `tab`'s computer as a detached conversation there with a
    /// reference tab here. Refused while that computer is not connected, is this Mac in a workspace of another computer,
    /// or either daemon is too old for the reference (the refusal names the computer to update).
    func chatPlace(besides tab: TabModel?, home: DaemonService) throws(AgentTabRefusal) -> RemoteChatPlace {
        #if DEBUG || CMUX_BENCH_HOOKS
        do throws(AgentTabRefusal) {
            let place = try decideChatPlace(besides: tab, home: home)
            DebugRemoteOrigin.notePlace(tab, verdict: place.machine.map { "machine:\(sessionName(of: $0))" } ?? "here"); return place
        } catch { DebugRemoteOrigin.notePlace(tab, verdict: "refused: \(error.message)"); throw error }
        #else
        try decideChatPlace(besides: tab, home: home)
        #endif
    }
    private func decideChatPlace(besides tab: TabModel?, home: DaemonService) throws(AgentTabRefusal) -> RemoteChatPlace {
        switch origin(of: tab, home: home) {
        case .home:
            return .here
        case .notConnected(let name): throw AgentTabRefusal(message: RemoteStrings.notConnected(name))
        case .unknown: throw AgentTabRefusal(message: RemoteStrings.computerUnknown)
        case .machine(let machine, let name, let folder):
            guard !machine.daemon.isLocal else { throw AgentTabRefusal(message: RemoteStrings.chatNeedsComputerWorkspace(name)) }
            let chats = [DaemonCapability.detachedConversations, .agentSessionStart, .agentSessionAttach].allSatisfy { machine.daemon.supports($0.rawValue) }
            guard chats else { throw AgentTabRefusal(message: RemoteStrings.chatNeedsUpdate(name)) }
            guard home.supports(DaemonCapability.remoteObjectTabs.rawValue) else { throw AgentTabRefusal(message: RemoteStrings.chatNeedsUpdate(sessionName(of: home))) }
            return .machine(machine, folder: folder)
        }
    }
    /// ``chatPlace(besides:home:)`` for a new chat (`asks` false: an existing session or a page, always here); nil when
    /// refused, with the refusal said.
    func chatPlace(besides tab: TabModel?, home: DaemonService, asks: Bool) -> RemoteChatPlace? {
        guard asks else { return .here }
        do throws(AgentTabRefusal) {
            return try chatPlace(besides: tab, home: home)
        } catch {
            services.registry.refuse(error.message)
            return nil
        }
    }
    /// Page `key`, opened beside `source`, chose a terminal, a chat or a browser: on `source`'s computer, the page closing once it exists (a refusal keeps it); false otherwise.
    func openFromPage(_ key: String, request: AgentPaneOpenTab, besides source: TabModel?, in pane: PaneController) -> Bool {
        if request.kind == .browser { // another computer's browser tab, or refused (D3); its pane's own, a pairing link, a profile not known: `replace` (it refuses)
            if case .new(let name)? = request.profile, MacScreenPages.pairingLinkRefusal(for: request.text) == nil { services.browserProfiles.makeProfile(name: name, refusingThrough: services.registry) { [weak self, weak pane] id in var made = request; made.profile = .existing(id); if let pane, self?.openFromPage(key, request: made, besides: source, in: pane) == false { NewTabPage.replace(key, with: made, cwd: made.cwd, in: pane) } }; return true } // Open in New Profile: made, then this same pick in it (another computer's, refused, or the page's own)
            let url = NewTabPage.browserURL(request, services: services), profile = request.profile?.existingID
            guard MacScreenPages.pairingLinkRefusal(for: request.text) == nil, (request.profile == nil || profile.map(services.browserProfiles.isKnown) == true) else { return false }
            return openBrowser(url, engine: BrowserEngineTag.engine(for: url), besides: source, in: pane, profile: profile) { [weak pane] _ in pane?.close([StripTabID(key)]) }
        }
        if request.kind == .agent || request.kind == .terminal, request.cloudTerminal == nil { switch origin(of: source, home: pane.daemon) { case .unknown: services.registry.refuse(RemoteStrings.computerUnknown); return true; case .notConnected(let name): services.registry.refuse(RemoteStrings.notConnected(name)); return true; default: break } } // a host's page whose host is not connected never opens on This Mac (D3)
        if request.kind == .agent, case .machine = origin(of: source, home: pane.daemon) {
            guard let place = chatPlace(besides: source, home: pane.daemon, asks: true) else { return true }
            let seed = AgentPaneSeedSource(AgentPaneSeed(cwd: place.folder, prompt: request.text.isEmpty ? nil : request.text))
            pane.openAgentTab(seed: seed, placed: false, place: place, then: { [weak pane] _ in pane?.close([StripTabID(key)]) })
            return true
        }
        guard request.kind == .terminal, request.cloudTerminal == nil, case .machine = origin(of: source, home: pane.daemon) else { return false }
        guard let text = request.run ? NewTabPage.command(request.text) : .some(request.text.isEmpty ? nil : request.text) else { return true } // Run: one line with its newline (a line break refuses, as on this Mac); `!`: typed as is
        return openTerminal(besides: source, in: pane.pane, home: pane.daemon, cwd: nil, typing: text) { [weak pane] surface in
            if surface != nil { pane?.close([StripTabID(key)]) }
        }
    }
    /// A browser tab beside `source` (D3; New Tab, a New Tab page pick, Insert New): `source`'s other computer's (``MachineLinks/newTab``), adopted in `pane`, or refused; false for `pane`'s own computer.
    func openBrowser(_ url: URL?, engine: String?, besides source: TabModel?, in pane: PaneController, profile: String? = nil, background: Bool = false, placementOwner: Bool = false, then: (@MainActor (SurfaceID) -> Void)? = nil) -> Bool {
        let wire = profile ?? pane.signInProfile().wire, engineProfile = profile.map { services.browserProfiles.book.engineProfile(for: $0) } ?? pane.signInProfile().engine // `profile`: the page's Open in Profile pick
        return services.machineLinks.newTab(url, engine: engine, source: source, holder: pane.daemon, profile: engineProfile) { [weak pane] in pane?.newBrowserTab(engine: BrowserEngineTag.cef.rawValue, adopting: $0, background: background, profile: wire, placementOwner: placementOwner, then: then) ?? false }
    }
    /// The daemon's split side for a pane edge: left and up land as right and down, then move to `edge`.
    static func direction(_ edge: PaneEdge) -> SplitDirection { edge == .left || edge == .right ? .right : .down }
}

extension RemoteTerminalService {
    /// A split from another computer's terminal shows in one frame on any side, before it answers (design 4.8): the reference tab
    /// names a terminal id chosen here and its pane shows now with its stand-in (`remote-terminal-tab-split-v1`), while
    /// `machine` makes the terminal; the pane attaches once both are done, and a refusal on either side takes the other
    /// back. False (nothing done) when the pane is not shown or a daemon cannot: the caller's path then waits for both.
    func splitNow(on machine: ConnectedMachine, beside pane: PaneModel, home: DaemonService, cwd: String?, edge: PaneEdge,
                  typing: String?, finished: (@MainActor (SurfaceID?) -> Void)?) -> Bool {
        let direction = Self.direction(edge)
        guard BrowserTabSplitCommand.isServed(remoteTerminalsBy: home), machine.daemon.supports(DaemonCapability.detachedTerminals.rawValue),
              let homeConnection = home.connection, let controller = services.paneController(for: pane), let content = controller.workspace else { return false }
        let ref = RemoteTerminalRef(sessionID: machine.session, terminalID: TerminalID.generate(), sessionName: sessionName(of: machine.daemon))
        let size = paneProjectedSplitTerminalSize(controller, axis: direction == .right ? .horizontal : .vertical) ?? servicesSinglePaneTerminalSize(services)
        let title = RemoteStrings.terminalOn(ref.sessionName), handle = pane.handle, intent = content.beginFocusIntent()
        expect(ref)
        let send = BrowserTabSplitCommand(pane: handle, direction: direction, remote: ref, title: title, before: edge == .left || edge == .top)
            .intendNow(on: home, layout: controller.isPinnedDockPane ? nil : content.layoutModel, shown: controller.layoutPaneID,
                       shownStandIn: { content.expectFocus(on: $0, generation: intent) })
        content.applyCurrent()
        let previous = content.pendingCreate, connection = machine.connection
        let work: ActionWork = Task { [weak self] in
            _ = await previous?.value
            let terminal = Task { try await connection.createDetachedTerminal(cwd: cwd, size: size, terminalID: ref.terminalID) }
            let shown: Result<SurfaceID?, any Error>
            do {
                shown = .success(try await send { try await homeConnection.newRemoteTerminalTab(ref, in: handle, title: title, size: size, split: $0).surface })
            } catch {
                shown = .failure(error)
            }
            let created = await terminal.result
            let made = try? created.get()
            self?.settle(ref, resource: made?.terminalResourceID)
            let surface = try? shown.get()
            finished?(made == nil ? nil : surface)
            if let surface, let error = created.failure {
                // The computer did not make the terminal: its pane goes, never an empty reference.
                _ = try? await homeConnection.closeTab(surface)
                return ActionWorkFailure("open terminal on machine", error)
            }
            guard let made, case .success(.some) = shown else {
                // The split was refused or closed first: the terminal made for it ends with no view.
                if made != nil { _ = try? await connection.setTerminalKeep(.terminal(ref.terminalID), keep: false) }
                return shown.failure.map { ActionWorkFailure("new-remote-terminal-tab", $0) }
            }
            if let typing, !typing.isEmpty, let resource = made.terminalResourceID {
                try? await connection.writeTerminal(resource, text: typing)
            }
            return nil
        }
        content.pendingCreate = work
        services.registry.trackOrRefuse(work)
        return true
    }
}

private extension Result {
    var failure: Failure? {
        guard case .failure(let error) = self else { return nil }
        return error
    }
}
