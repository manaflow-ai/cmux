import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDesign
import Foundation

extension CloudHandlers {
    /// Whether `invocation` is an agent's: a cmux MCP run, or one naming the agent chat that sent it.
    static func isAgent(_ invocation: ActionInvocation) -> Bool {
        invocation.origin == .mcp || invocation.callerAgentSession != nil
    }

    /// Wires chat uploads (SSH peer + local) and Move to SSH Machine (`agent.moveToMachine`).
    static func bindMove(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        // Files dropped or pasted into a chat of an ssh peer's acpmux go to that peer (``AgentPeerUploads``);
        // in a chat on this Mac, files the composer can't attach are saved here (``AgentChatUploads``).
        services.agentTabs.uploader = { [weak services] tab in
            services.flatMap {
                AgentPeerUploads.uploader(tab: tab, services: $0)
                    ?? AgentChatUploads.uploader(tab: tab, services: $0)
            }
        }
        services.agentTabs.uploadStager = { [weak services] tab in
            services.flatMap {
                AgentPeerUploads.stager(tab: tab, services: $0)
                    ?? AgentChatUploads.stager(tab: tab, services: $0)
            }
        }
        services.agentTabs.localPaths = { [weak services] tab in
            guard let services else { return false }
            return AgentPeerUploads.target(tab: tab, services: services) == nil
                && services.agentTabs.gitLink?(tab)?.isLocal == true
        }
        bindSSHMove(into: registry, context: context)
    }

    /// Move to SSH Machine (`agent.moveToMachine`): a started chat to a machine added over SSH, between
    /// two, or back to this Mac, through acpmux's own transfer (``SSHChatMoveRun``; Rust decides the
    /// targets and the call). This reads the chat, runs the move, opens the chat where it went (as a
    /// moved-in chat opens) and closes the old tab, whose chat moved away.
    static func bindSSHMove(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        var moveChoices: [ActionEnumCase] = []
        let previousSuggestions = registry.argumentSuggestions
        registry.argumentSuggestions = { source in
            source == "chatMoveTargets" ? moveChoices : (previousSuggestions?(source) ?? [])
        }
        registry.bindEffect("agent.moveToMachine") { invocation in
            guard !isAgent(invocation) else { return .refused(SSHChatMoveStrings.personOnly) }
            guard let (tab, _) = context.daemonTab(invocation) else { return .done }
            let key = services.agentTabs.tabKey(of: tab)
            guard let acpmux = QuitAgents.environment(services), var record = services.agentTabs.record(for: key)?.record else { return .refused(SSHChatMoveStrings.failed) }
            record.session = record.session ?? services.agentTabs.sessions[key]
            guard let chat = CloudMoveTargets.chat(record: record, machine: key.machine, services: services) else { return .refused(SSHChatMoveStrings.failed) }
            let target = invocation["machine"]?.stringValue
            let interactive = !registry.isCapturingRefusal && !invocation.viaControlSocket && invocation.origin == .user
            if target == nil && !interactive { return .refused(SSHChatMoveStrings.failed) }
            var pinned = invocation.onMachine(key.machine)
            pinned.target = ActionTargetRef(kind: .tab, id: key.key)
            let options = SSHChatMoveStrings.options(invocation)
            // action-wait-allow: acpmux moves the chat over ssh (another process); where it went is known only once the move answers
            return .waiting(.externalProcess) {
                let peers = ((try? await AcpmuxPeerList(socketPath: acpmux.socketPath).peers()) ?? []).map { CloudMoveTargetRules.Peer(name: $0.name, url: $0.url ?? "") }
                if target == nil {
                    guard let choices = await SSHChatMoveStrings.choices(chat, peers: peers, ask: { try await acpmux.catalogCall("_acpmux/move_targets", params: $0) })
                    else { return ActionWorkFailure(SSHChatMoveStrings.failed) }
                    moveChoices = choices
                    guard registry.ask("agent.moveToMachine", pinned, ActionArgumentAsk(argument: "machine")) else {
                        return ActionWorkFailure(SSHChatMoveStrings.failed)
                    }
                    return nil
                }
                let run = SSHChatMoveRun(executable: acpmux.executable, environment: await SSHService.environment().merging(acpmux.childEnvironment) { $1 })
                var outcome = await SSHChatMoveStrings.placeMove(chat, to: target, peers: peers, call: { try await acpmux.catalogCall($0, params: $1, deadline: .seconds(30)) }, fallback: { await run.run(chat, to: target, peers: peers, options: options) })
                if case .needsConfirmation(let code, let dirty) = outcome {
                    guard interactive else { return ActionWorkFailure(SSHChatMoveStrings.message(outcome)) }
                    let scope: CmuxDialogScope = services.windows.active?.window.map(CmuxDialogScope.window) ?? .app
                    let answer = await CmuxDialogCenter.shared.present(SSHChatMoveStrings.confirm(running: code == "running_turn", dirty: dirty), in: scope)
                    guard let confirmed = SSHChatMoveStrings.options(options, answer: answer, dirty: dirty) else { return nil }
                    outcome = await run.run(chat, to: target, peers: peers, options: confirmed)
                }
                guard case .moved(let moved) = outcome else { return ActionWorkFailure(SSHChatMoveStrings.message(outcome)) }
                if options.dryRun { return nil }
                // The view stays where it was (Leo, 2026-12-13: "the view of it should be able to still stay on one mac"): the
                // moved chat opens as a tab at the old tab's place in the same pane, so its sidebar row and pane do not change;
                // only without that pane does it open in a workspace of its own.
                let inPlace = await openMovedInPlace(moved, replacing: tab, services: services)
                if !inPlace {
                    guard (try? await services.sessionTransfer.openChat(moved, title: tab.titleText)) != nil else { return ActionWorkFailure(SSHChatMoveStrings.tabFailed) }
                }
                try? await services.machines.daemon(forTab: tab).connection?.closeTabs([tab.surface], endTerminals: false, reason: .sessionEnd)
                return nil
            }
        }
    }
}

extension CloudHandlers {
    /// Opens moved chat `session` as a tab in `tab`'s pane at `tab`'s index, selected when `tab` was the shown one. False
    /// when the pane is gone or the tab could not be made; the caller then opens it in a workspace of its own.
    @MainActor static func openMovedInPlace(_ session: String, replacing tab: TabModel, services: AppServices) async -> Bool {
        let daemon = services.machines.daemon(forTab: tab)
        guard let pane = daemon.store.pane(holding: tab), let index = pane.tabs.firstIndex(where: { $0 === tab }) else { return false }
        let shown = pane.defaultTabIndex == index
        guard let pending = try? services.agentTabs.open(in: pane.handle, of: daemon, session: session),
              let created = try? await pending.value() else { return false }
        _ = try? await daemon.connection?.moveTab(created.surface, to: pane.handle, index: index)
        if shown { services.agentTabs.selectInPaneScoped(AgentTabKey(machine: daemon.machineID, key: created.key)) }
        return true
    }
}
