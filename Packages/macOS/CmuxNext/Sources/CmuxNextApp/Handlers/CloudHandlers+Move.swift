import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextDaemonService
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
        bindCloudMove(into: registry, context: context)
        bindSSHMove(into: registry, context: context)
    }

    /// Moves a chat through the bundled Rust CLI. Rust owns the transfer, wait and readback; the app only
    /// supplies the scoped tab and destination and reports the CLI's structured answer to action callers.
    static func bindCloudMove(into registry: ActionRegistry, context: AppActionContext) {
        let services = context.services
        let call = CloudCLICall(cli: services.bundledCLI)

        registry.bindEffect("cloudMove") { invocation in
            guard let (tab, _) = context.daemonTab(invocation) else { return .done }
            guard invocation.arguments["path"] == nil else {
                return .refused("cloudMove no longer accepts a path argument")
            }
            guard let rawMachine = invocation["machine"]?.targetValue?.id ?? invocation["machine"]?.stringValue,
                  !rawMachine.isEmpty else {
                return .refused(CloudStrings.noMachine)
            }
            let machine = rawMachine.hasPrefix("machine:") ? String(rawMachine.dropFirst("machine:".count)) : rawMachine
            guard !machine.isEmpty else { return .refused(CloudStrings.noMachine) }
            guard let acpmux = QuitAgents.environment(services) else { return .refused(SSHChatMoveStrings.failed) }
            let environment = CloudMachineIO.childEnvironment().merging(acpmux.childEnvironment) { _, value in value }
            let key = services.agentTabs.tabKey(of: tab)
            return .waiting(.externalProcess) {
                await Self.runCloudMove(call: call, arguments: ["cloud", "move", "--target", "tab:\(key.key)", "--machine", "machine:\(machine)"],
                                        environment: environment, label: "cloud move")
            }
        }

        registry.bindEffect("cloudBringBack") { invocation in
            guard let (tab, _) = context.daemonTab(invocation) else { return .done }
            guard invocation.arguments["path"] == nil, invocation.arguments["machine"] == nil else {
                return .refused("cloudBringBack does not accept path or machine arguments")
            }
            guard let acpmux = QuitAgents.environment(services) else { return .refused(SSHChatMoveStrings.failed) }
            let environment = CloudMachineIO.childEnvironment().merging(acpmux.childEnvironment) { _, value in value }
            let key = services.agentTabs.tabKey(of: tab)
            return .waiting(.externalProcess) {
                await Self.runCloudMove(call: call, arguments: ["cloud", "bring-back", "--target", "tab:\(key.key)"],
                                        environment: environment, label: "cloud bring-back")
            }
        }
    }

    private static func runCloudMove(_ call: CloudCLICall, arguments: [String], environment: [String: String]?, label: String) async -> ActionWorkFailure? {
        do {
            let answer = try await call.run(arguments, stdin: Data(), timeout: .seconds(1_560), environment: environment)
            return cloudFailure(answer, label: label)
        } catch let failure as ActionWorkFailure {
            return failure
        } catch {
            return ActionWorkFailure("\(label) failed: \(error)", mayHaveApplied: true)
        }
    }

    private static func cloudFailure(_ data: Data, label: String) -> ActionWorkFailure? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ActionWorkFailure("\(label) returned invalid JSON", mayHaveApplied: true)
        }
        if root["ok"] as? Bool == true { return nil }
        let error = root["error"] as? [String: Any] ?? root
        let code = (error["code"] as? String) ?? (root["code"] as? String)
        let message = (error["message"] as? String)
            ?? (root["message"] as? String)
            ?? (root["error"] as? String)
        guard code != nil || message != nil || root["ok"] as? Bool == false else { return nil }
        let detailsObject = (error["details"] as? [String: Any]) ?? (root["details"] as? [String: Any]) ?? [:]
        let details = detailsObject.reduce(into: [String: String]()) { result, item in
            if !(item.value is NSNull) { result[item.key] = String(describing: item.value) }
        }
        return ActionWorkFailure(code: code ?? "cloud_move_failed", reason: message ?? "\(label) failed", details: details)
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
            let options = CloudMoveTargetRules.MoveOptions(
                afterTurn: invocation["afterTurn"]?.boolValue == true,
                interrupt: invocation["interrupt"]?.boolValue == true,
                carryChanges: invocation["carryChanges"]?.boolValue == true,
                leaveDirty: invocation["leaveDirty"]?.boolValue == true,
                dryRun: invocation["dryRun"]?.boolValue == true
            )
            // action-wait-allow: acpmux moves the chat over ssh (another process); where it went is known only once the move answers
            return .waiting(.externalProcess) {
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
