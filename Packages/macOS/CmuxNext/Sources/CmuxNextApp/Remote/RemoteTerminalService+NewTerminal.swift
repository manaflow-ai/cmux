import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService

extension RemoteTerminalService {
    /// The one resolver of every create without its own target (split, new tab, the New Tab page, New Chat): the
    /// computer and folder of `tab`, the focused tab of a pane homed on `home`.
    func origin(of tab: TabModel?, home: DaemonService) -> WorkOrigin {
        guard let tab, tab.kind == .remoteTerminal, let ref = tab.remote, ref.sessionID != home.identity?.sessionID else { return .home }
        let daemon = services.machines.daemon(session: ref.sessionID)
        if daemon === home { return .home }
        guard let machine = ConnectedMachine(daemon) else { return .notConnected(name: daemon == nil ? ref.sessionName : machineName(ref)) }
        let reported = services.cache.existingTerminal(tab.id)?.session.model.workingDirectory
        return .machine(machine, name: machineName(ref), folder: reported.flatMap(TabModel.path(reported:)) ?? machine.daemon.store.tab(terminal: ref.terminalID)?.cwd)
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
        case .notConnected(let name):
            services.registry.refuse(RemoteStrings.notConnected(name))
        case .machine(let machine, _, let folder):
            if let edge, edge == .right || edge == .bottom,
               splitNow(on: machine, beside: pane, home: home, cwd: cwd ?? folder, direction: Self.direction(edge), typing: typing, finished: finished) { return true }
            if let failure = openTerminal(on: machine.daemon, in: pane, home: home, cwd: cwd ?? folder, splitting: edge.map(Self.direction),
                                          typing: typing, edge: edge, finished: finished) {
                services.registry.refuse(failure: failure)
            }
        }
        return true
    }
    /// Why a new chat beside `tab` cannot open: `tab` is another computer's, a chat of that computer cannot sit in a
    /// workspace homed here yet, and one of this Mac would break D3. Nil on the pane's own computer.
    func chatRefusal(besides tab: TabModel?, home: DaemonService) -> String? {
        switch origin(of: tab, home: home) {
        case .home: nil
        case .machine(_, let name, _), .notConnected(let name): RemoteStrings.chatNeedsComputerWorkspace(name)
        }
    }
    /// ``chatRefusal(besides:home:)``, refused (true) when there is one; nothing opens.
    func refusesChat(besides tab: TabModel?, home: DaemonService) -> Bool {
        guard let refusal = chatRefusal(besides: tab, home: home) else { return false }
        services.registry.refuse(refusal)
        return true
    }
    /// Page `key`, opened beside `source`, chose a terminal or a chat: a terminal opens on `source`'s computer and the
    /// page closes once it exists (a refusal keeps it); a chat there is refused. False for any other choice or source.
    func openFromPage(_ key: String, request: AgentPaneOpenTab, besides source: TabModel?, in pane: PaneController) -> Bool {
        if request.kind == .agent { return refusesChat(besides: source, home: pane.daemon) }
        guard request.kind == .terminal, request.cloudTerminal == nil, case .machine = origin(of: source, home: pane.daemon) else { return false }
        // Run: one line with its newline (a line break refuses, as on this Mac); `!`: typed as is.
        guard let text = request.run ? NewTabPage.command(request.text) : .some(request.text.isEmpty ? nil : request.text) else { return true }
        return openTerminal(besides: source, in: pane.pane, home: pane.daemon, cwd: nil, typing: text) { [weak pane] surface in
            if surface != nil { pane?.close([StripTabID(key)]) }
        }
    }
    /// The daemon's split side for a pane edge: left and up land as right and down, then move to `edge`.
    static func direction(_ edge: PaneEdge) -> SplitDirection { edge == .left || edge == .right ? .right : .down }
}

extension RemoteTerminalService {
    /// A split from another computer's terminal shows in one frame, before that computer answers (remote-spaces-DESIGN.md
    /// 4.8, "It feels local"), as a split of this Mac's terminal does. The reference tab names a terminal id chosen here; its pane shows now with its stand-in
    /// (`remote-terminal-tab-split-v1`, ``BrowserTabSplitCommand``), the pane's own daemon makes it, and `machine` makes
    /// the terminal meanwhile. The pane attaches once both are done; a refusal on either side takes the other back.
    /// False (nothing done) when the pane is not shown or a daemon cannot: the caller's path then waits for both.
    func splitNow(on machine: ConnectedMachine, beside pane: PaneModel, home: DaemonService, cwd: String?, direction: SplitDirection,
                  typing: String?, finished: (@MainActor (SurfaceID?) -> Void)?) -> Bool {
        guard BrowserTabSplitCommand.isServed(remoteTerminalsBy: home), machine.daemon.supports(DaemonCapability.detachedTerminals.rawValue),
              let homeConnection = home.connection, let controller = services.paneController(for: pane), let content = controller.workspace else { return false }
        let ref = RemoteTerminalRef(sessionID: machine.session, terminalID: TerminalID.generate(), sessionName: sessionName(of: machine.daemon))
        let size = paneProjectedSplitTerminalSize(controller, axis: direction == .right ? .horizontal : .vertical) ?? servicesSinglePaneTerminalSize(services)
        let title = RemoteStrings.terminalOn(ref.sessionName), handle = pane.handle, intent = content.beginFocusIntent()
        expect(ref)
        let send = BrowserTabSplitCommand(pane: handle, direction: direction, remote: ref, title: title)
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
