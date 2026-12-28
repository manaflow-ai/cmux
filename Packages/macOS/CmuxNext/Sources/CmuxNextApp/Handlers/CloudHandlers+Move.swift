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

    /// Wires chat uploads, Session Info / header move targets, and Move to Machine (`agent.moveToMachine`).
    static func bindMove(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        services.agentTabs.uploader = { [weak services] tab in services.flatMap { AgentPeerUploads.uploader(tab: tab, services: $0) ?? AgentChatUploads.uploader(tab: tab, services: $0) } }
        services.agentTabs.uploadStager = { [weak services] tab in services.flatMap { AgentPeerUploads.stager(tab: tab, services: $0) ?? AgentChatUploads.stager(tab: tab, services: $0) } }
        services.agentTabs.localPaths = { [weak services] tab in services.map { AgentPeerUploads.target(tab: tab, services: $0) == nil && $0.agentTabs.gitLink?(tab)?.isLocal == true } ?? false }
        services.agentTabs.machineTargets = { [weak services] tab in
            guard let services else { return [] }; services.devices.warmDevicesIfNeeded()
            return CloudMoveTargets.chat(for: services.agentTabs.resolvedKey(tab), services: services).map { CloudMoveTargetRules().targets($0).map { AgentPaneMoveTarget(id: $0.id, label: $0.label, status: $0.status ?? "", kind: $0.kind) } } ?? []
        }
        let moveAction: @MainActor (AgentTabKey, String) -> (ActionID, ActionInvocation)? = { [weak services] tab, machine in
            guard let services else { return nil }; let key = services.agentTabs.resolvedKey(tab)
            guard let chat = CloudMoveTargets.chat(for: key, services: services), let target = CloudMoveTargetRules().target(id: machine, for: chat) else { return nil }
            return (ActionID(rawValue: target.action), ActionInvocation(target: ActionTargetRef(kind: .tab, id: key.key), arguments: ["machine": .string(target.id)], origin: .user).onMachine(key.machine))
        }
        services.agentTabs.moveAgentToMachine = { [weak registry] tab, machine in guard let registry, let (id, inv) = moveAction(tab, machine) else { return false }; return registry.perform(id, invocation: inv) }
        services.agentTabs.moveAgentToMachineAsync = { [weak registry] tab, machine in guard let registry, let (id, inv) = moveAction(tab, machine) else { return .notRun }; let (ran, awaited, failure) = await registry.performAwaitingWork(id, invocation: inv); return !ran ? .notRun : failure.map { $0.notice(title: nil).map(AgentPaneMoveOutcome.refused) ?? .notRun } ?? (awaited ? .completed : .started) }
        bindSSHMove(into: registry, context: context)
    }

    static func bindSSHMove(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services; var moveChoices: [ActionEnumCase] = []; let previousSuggestions = registry.argumentSuggestions
        registry.argumentSuggestions = { source in source == "chatMoveTargets" ? moveChoices : (previousSuggestions?(source) ?? []) }
        registry.bindEffect("agent.moveToMachine") { invocation in
            guard !isAgent(invocation) else { return .refused(SSHChatMoveStrings.personOnly) }
            guard let (tab, _) = context.daemonTab(invocation) else { return .done }
            let key = services.agentTabs.tabKey(of: tab)
            guard let acpmux = QuitAgents.environment(services), var mutableRecord = services.agentTabs.record(for: key)?.record else { return .refused(SSHChatMoveStrings.failed) }
            mutableRecord.session = mutableRecord.session ?? services.agentTabs.sessions[key]
            let record = mutableRecord
            let target = invocation["machine"]?.stringValue
            let interactive = !registry.isCapturingRefusal && !invocation.viaControlSocket && invocation.origin == .user
            if target == nil && !interactive { return .refused(SSHChatMoveStrings.failed) }
            var pinned = invocation.onMachine(key.machine)
            pinned.target = ActionTargetRef(kind: .tab, id: key.key)
            let options = CloudMoveTargetRules.MoveOptions(
                afterTurn: invocation["afterTurn"]?.boolValue == true, interrupt: invocation["interrupt"]?.boolValue == true,
                carryChanges: invocation["carryChanges"]?.boolValue == true, leaveDirty: invocation["leaveDirty"]?.boolValue == true, dryRun: invocation["dryRun"]?.boolValue == true)
            // action-wait-allow: acpmux moves the chat over ssh (another process); where it went is known only once the move answers
            return .waiting(.externalProcess) {
                _ = await services.devices.readDevicesIfNeeded()
                guard let chat = CloudMoveTargets.chat(record: record, machine: key.machine, services: services) else { return ActionWorkFailure(SSHChatMoveStrings.failed) }
                let peers = ((try? await AcpmuxPeerList(socketPath: acpmux.socketPath).peers()) ?? []).map { CloudMoveTargetRules.Peer(name: $0.name, url: $0.url ?? "") }
                if target == nil {
                    var params: [String: any Sendable] = [:]
                    if case .success(let call) = CloudMoveTargetRules().sshMove(chat, to: "auto", peers: peers),
                       let source = call.source { params["source"] = source }
                    guard let data = try? await acpmux.catalogCall("_acpmux/move_targets", params: params),
                          let reply = await CloudMoveTargetRules().paletteReply(data) else {
                        return ActionWorkFailure(SSHChatMoveStrings.failed)
                    }
                    moveChoices = reply.targets.filter { $0.reason == nil }.map {
                        ActionEnumCase(value: $0.id, title: $0.label, subtitle: $0.status)
                    }
                    guard registry.ask("agent.moveToMachine", pinned, ActionArgumentAsk(argument: "machine")) else {
                        return ActionWorkFailure(SSHChatMoveStrings.failed)
                    }
                    return nil
                }
                let run = SSHChatMoveRun(executable: acpmux.executable, environment: await SSHService.environment().merging(acpmux.childEnvironment) { $1 })
                var outcome = await run.run(chat, to: target, peers: peers, options: options)
                if case .needsConfirmation(let code, let dirty) = outcome {
                    guard interactive else { return ActionWorkFailure(SSHChatMoveStrings.message(outcome)) }
                    let running = code == "running_turn"
                    let buttons: [CmuxDialogButton] = running
                        ? [.cancel(), .init(id: "now", title: SSHChatMoveStrings.moveNow, key: "m"),
                           .init(id: "after", title: SSHChatMoveStrings.afterTurn, role: .default)]
                        : [.cancel(), .init(id: "carry", title: SSHChatMoveStrings.carryChanges, role: .default)]
                    let spec = CmuxDialogSpec(title: SSHChatMoveStrings.moveTitle,
                        lines: [dirty == true ? SSHChatMoveStrings.dirty : SSHChatMoveStrings.running],
                        buttons: buttons, identifier: "chat.move.confirm")
                    let scope: CmuxDialogScope = services.windows.active?.window.map(CmuxDialogScope.window) ?? .app
                    let answer = await CmuxDialogCenter.shared.present(spec, in: scope)
                    guard !answer.isCancel, !answer.isDismissal else { return nil }
                    var confirmed = options
                    confirmed.afterTurn = answer.button == "after"
                    confirmed.interrupt = answer.button == "now"
                    confirmed.carryChanges = dirty == true && !confirmed.leaveDirty
                    outcome = await run.run(chat, to: target, peers: peers, options: confirmed)
                }
                guard case .moved(let moved) = outcome else { return ActionWorkFailure(SSHChatMoveStrings.message(outcome)) }
                if options.dryRun { return nil }
                guard (try? await services.sessionTransfer.openChat(moved, title: tab.titleText)) != nil else { return ActionWorkFailure(SSHChatMoveStrings.tabFailed) }
                try? await services.machines.daemon(forTab: tab).connection?.closeTabs([tab.surface], endTerminals: false, reason: .sessionEnd)
                return nil
            }
        }
    }
}
