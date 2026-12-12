import AppKit
import CmuxNextActions
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextWindowRules

/// Where a new terminal runs; Rust decides (cmux-window-rules `new_terminal`), each session creates its own terminal.
/// Beside another machine's terminal: that machine (cx-2s5t). Beside a Cloud chat: its machine, in the agent's folder,
/// unless asked for this Mac (Leo, 2026-12-01: "a new terminal would be inside that VM"). A paused or not yet answering
/// machine is woken and waited on ("Waking <machine>"), on its daemon's own answer, never its "running".
extension RemoteTerminalService {
    func machine(of tab: TabModel?, home: DaemonService) -> DaemonService? {
        guard let tab, tab.kind == .remoteTerminal, let ref = tab.remote,
              let machine = services.machines.daemon(session: ref.sessionID), machine !== home else { return nil }
        return machine
    }

    /// The Cloud chat a tab of this Mac in `pane`'s workspace shows in place: the selected tab's, the pane's, the workspace's.
    func cloudChat(in pane: PaneModel, home: DaemonService, selected: TabModel?) -> (session: CloudMachineSession, chat: AgentTabKey)? {
        let fronts = services.agentTabs.frontedChats
        guard home.isLocal, !fronts.isEmpty else { return nil }
        let tabs = [selected].compactMap { $0 } + pane.tabs + (home.store.workspace(containing: pane.handle)?.screens.flatMap(\.panes).flatMap(\.tabs) ?? [])
        return tabs.lazy.compactMap { tab in fronts.front(of: AgentTabKey(machine: home.machineID, key: tab.id)).flatMap { front in
            self.services.machines.session(front.machine).map { ($0, front.tab) } } }.first
    }

    func newTerminalPlace(besides tab: TabModel?, in pane: PaneModel, home: DaemonService, onThisMac: Bool)
        -> (place: NewTerminalRules.Place, machine: DaemonService?, chat: (session: CloudMachineSession, chat: AgentTabKey)?) {
        let selected = machine(of: tab, home: home), chat = cloudChat(in: pane, home: home, selected: tab)
        let facts = NewTerminalRules.Facts(onThisMac: onThisMac, opensOnChatMachine: NewTerminalMachineSetting.opensOnChatMachine(services.settings?.snapshot.root),
                                           paneOnThisMac: home.isLocal, selectedMachine: selected?.machineID, chatMachine: chat?.session.machineID)
        // A pinned FFI without the rule: beside another machine's terminal it opens there, as before.
        let place = NewTerminalRules().place(facts) ?? (selected.map { .machine($0.machineID, chat: false) } ?? .pane)
        switch place {
        case .machine(_, chat: true): return (place, chat?.session.daemon, chat)
        case .machine: return (place, selected, nil)
        case .thisMac: return (place, services.machines.local, nil)
        case .pane: return (place, nil, nil)
        }
    }

    /// Opens a new terminal in `pane` where ``newTerminalPlace(besides:in:home:onThisMac:)`` says; false: the pane's own tab.
    func openTerminal(besides tab: TabModel?, in pane: PaneModel, home: DaemonService, cwd: String?, onThisMac: Bool = false, splitting: SplitDirection? = nil) -> Bool {
        let (place, machine, chat) = newTerminalPlace(besides: tab, in: pane, home: home, onThisMac: onThisMac)
        guard let machine, place != .pane else { return false }
        let start = chat.map { folder(of: $0.chat, on: $0.session) } ?? (place == .thisMac ? nil : cwd) // never this Mac's path on the machine
        openWhenAwake(machine, cloud: chat?.session ?? services.machines.session(machine.machineID), in: pane, home: home, cwd: start, splitting: splitting)
        return true
    }

    /// `cloud terminal` on a machine whose chat a tab of this Mac shows: beside that chat, never a separate workspace.
    func besideChat(on session: CloudMachineSession) -> [String: ActionResultValue]? {
        guard let (mac, front) = services.agentTabs.frontedChats.fronts(onMachine: session.machineID).first,
              let (tab, pane) = services.locateTab(mac.key, onMachine: mac.machine) else { return nil }
        openWhenAwake(session.daemon, cloud: session, in: pane, home: services.machines.daemon(forTab: tab), cwd: folder(of: front.tab, on: session))
        return ["machine_id": .string(session.machineID), "workspace_id": .string(services.workspaceID(ofTab: mac.key) ?? "")]
    }

    private func folder(of chat: AgentTabKey, on session: CloudMachineSession) -> String? {
        services.agentTabs.terminalFolder(of: chat.key, machine: chat.machine, on: session.daemon) ?? session.daemon.store.tab(id: chat.key)?.cwd
    }

    /// `openTerminal(on:…)` once `machine` answers; the header's Terminal and every New Terminal Tab share it. Each step is
    /// Rust's (`new_terminal::wake_step`, bounded by its deadline).
    func openWhenAwake(_ machine: DaemonService, cloud: CloudMachineSession?, in pane: PaneModel, home: DaemonService, cwd: String?,
                       splitting direction: SplitDirection? = nil, placed: (@MainActor (SurfaceID) -> Void)? = nil,
                       finished: (@MainActor (SurfaceID?) -> Void)? = nil) {
        let open = { [weak self] in self?.openTerminal(on: machine, in: pane, home: home, cwd: cwd, splitting: direction, placed: placed, finished: finished) }
        guard let cloud, !answers(machine) else { if let failure = open() { services.registry.refuse(failure: failure) }; return }
        let services = services, name = cloud.machine.title, started = ContinuousClock.now
        let toast = services.windows.active?.window.map { CmuxToastCenter.shared.show(CmuxToast(id: "terminal-waking-\(cloud.machineID)",
            message: RemoteStrings.wakingForTerminal(name), duration: CmuxToast.untilClosed, oneWindow: true, working: true), in: $0) }
        // task-owner: one wait per new terminal; each turn awaits the machine's change (1 s at most) and the rule ends it past its deadline
        services.registry.trackOrRefuse(Task { [weak self] in
            defer { toast?.dismiss() }
            var kicked = false
            for _ in 0 ..< 600 { // the rule's deadline ends it first
                guard let self else { return nil }
                let elapsed = started.duration(to: .now).components, ms = UInt64(max(0, elapsed.seconds)) * 1000 + UInt64(max(0, elapsed.attoseconds / 1_000_000_000_000_000))
                let facts = NewTerminalRules.WakeFacts(answers: answers(machine), paused: cloud.machine.status == .paused, waking: kicked || cloud.resuming,
                                                       refused: kicked && (cloud.linkRefusal.refused || cloud.resumeFailure != nil),
                                                       gone: services.cloud.hasLoadedCurrentMachines && !services.cloud.listedMachineIDs.contains(cloud.machineID), elapsedMs: ms)
                switch NewTerminalRules().wake(facts) ?? (facts.answers ? .open : .giveUp("timedOut")) {
                case .open: return open()
                case .resume, .connect: kicked = true; cloud.attach(origin: .user)
                case .wait: break
                case .giveUp(let reason): finished?(nil); return ActionWorkFailure(cloud.resumeFailure ?? RemoteStrings.wakeGaveUp(reason, machine: name))
                }
                _ = await CloudWait.holds(within: .seconds(1)) { [weak self] in self?.answers(machine) ?? true }
            }
            return ActionWorkFailure(RemoteStrings.wakeTimedOut(name))
        })
    }

    /// `machine`'s daemon answers: connected, its tree loaded, its session named.
    func answers(_ machine: DaemonService) -> Bool {
        machine.connection != nil && machine.store.isLoaded && machine.store.generation != nil && machine.identity?.sessionID != nil
    }
}
