import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSettings

/// Account, SSH secret delivery, SSH chat move, Hosted Chief computer-control, and Cloud v2's New Cloud Machine and
/// New Cloud Workspace actions. Any retired Cloud v1 actions in the Action Catalog fall through to `bindUnavailable`.
enum CloudHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        let cloud = context.services.cloud
        let reason: @MainActor () -> String? = { cloud.unavailableReason }
        bindComputerControl(into: registry, context: context)
        bindAccount(into: registry, context: context, reason: reason)
        bindNewMachine(into: registry, context: context, reason: reason)
        bindMove(into: registry, context: context)
        bindOwnMachineSecrets(into: registry, context: context)
        PaletteVerbActions(host: context.services).bindSecretRemove(into: registry)
        // Any retired or unbound .cloud catalog action stays covered and names the action.
        for id in registry.unboundActionIDs(in: [.cloud]) { registry.bindUnavailable(id, reason: MiscHandlerStrings.cloudUnbound(id)) }
    }

    /// New Cloud Machine (Shift-Cmd-Y) makes a Cloud v2 machine of the active team; New Cloud Workspace (Cmd-Y) opens a
    /// workspace whose first chat starts on the named machine, else the last usable one, else a new one
    /// (``CloudV2MachineFlow``). A run that is not the person's own asks them first (a machine costs money). Progress
    /// and the result are toasts; the machine list re-reads once a machine is made.
    static func bindNewMachine(into registry: ActionRegistry, context: AppActionContext, reason: @escaping @MainActor () -> String?) {
        let services = context.services
        let request = { @MainActor (invocation: ActionInvocation) throws -> CloudV2MachineFlow.Request in
            try CloudV2MachineFlow.request(invocation, defaultSize: services.settings.map { CloudNewWorkspaceSetting().defaultMachineSize(in: $0.snapshot.root).rawValue })
        }
        // The create itself, after the person's yes: progress, then the result toast and a fresh machine list.
        let create = { @MainActor (asked: CloudV2MachineFlow.Request, flow: CloudV2MachineFlow, invocation: ActionInvocation) async throws -> CloudV2Machine in
            guard await approved(asked, invocation, context) else { throw CloudV2MachineFlow.Refused(CloudStrings.createDeclined) }
            CloudPresenter.show(CloudV2MachineFlow.creating, "", in: window(context))
            let machine = try await flow.create(asked)
            services.agentTabs.cloudMachines.publishTeamChange() // every page reads the machine list again
            CloudPresenter.show(CloudV2MachineFlow.createdTitle, CloudV2MachineFlow.createdBody(machine.name), in: window(context))
            return machine
        }
        bind("newCloudMachine", registry, reason: reason) { invocation in
            let asked = try request(invocation), flow = CloudV2MachineFlow(api: services.cloud.v2Machines)
            let shows = !registry.isCapturingWork // a capturing caller (CLI, MCP) reads the failure itself
            registry.track(result: Task { () -> Result<[String: ActionResultValue], ActionWorkFailure> in
                do {
                    let machine = try await create(asked, flow, invocation)
                    return .success(CloudV2MachineFlow.result(machine))
                } catch { return .failure(failed("new cloud machine", error, context, shows: shows)) }
            })
        }
        bind("newCloudWorkspace", registry, reason: reason) { invocation in
            let target = invocation.target.flatMap { $0.kind == .machine ? $0.id : nil }, flow = CloudV2MachineFlow(api: services.cloud.v2Machines)
            let shows = !registry.isCapturingWork
            registry.track(result: Task { () -> Result<[String: ActionResultValue], ActionWorkFailure> in
                do {
                    let found = try await flow.existing(target: target)
                    let machine: CloudV2Machine
                    if let found { machine = found } else { machine = try await create(request(invocation), flow, invocation) }
                    let seed = AgentPaneSeedSource(AgentPaneSeed.picksCloud(machine: machine.id, name: machine.name))
                    guard AgentHandlers.openChatWorkspace(invocation, context: context, seed: seed, cloud: true) else {
                        throw CloudV2MachineFlow.Refused(CloudStrings.newWorkspaceNoWindow)
                    }
                    return .success(CloudV2MachineFlow.result(machine, created: found == nil))
                } catch { return .failure(failed("new cloud workspace", error, context, shows: shows)) }
            })
        }
    }

    /// Whether the create may go on: the person's own run always; another (an agent, a script, a page) once the person
    /// clicks Create in the money confirmation only they can answer (``CloudPresenter/createConfirmIdentifier``).
    private static func approved(_ request: CloudV2MachineFlow.Request, _ invocation: ActionInvocation, _ context: AppActionContext) async -> Bool {
        if origin(of: invocation) == .user, invocation.isPersonsOwnRun { return true }
        var lines = [CloudStrings.createRequestDetail]
        if let shape = CloudV2Machine(id: "", name: "", size: request.size, state: "creating").shape {
            lines.append(CloudStrings.createConfirmSize(cpu: shape.cpu, memoryGB: shape.memoryMb / 1024, diskGB: shape.diskMb / 1024))
        }
        if let name = request.name { lines.append(CloudStrings.createConfirmName(name)) }
        return await withCheckedContinuation { done in
            CloudPresenter.confirm(CloudStrings.createConfirmTitle, lines.joined(separator: "\n"), button: CloudStrings.createConfirmButton,
                                   identifier: CloudPresenter.createConfirmIdentifier, in: window(context)) { done.resume(returning: $0) }
        }
    }

    /// A failed create or open: logged, shown when `shows` (no caller awaits the run), and the run's failure.
    private static func failed(_ label: String, _ error: any Error, _ context: AppActionContext, shows: Bool) -> ActionWorkFailure {
        context.services.cloud.logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
        if (error as? CloudV2MachineAPI.Refusal)?.signedOut == true {
            if shows { context.services.registry.refuse(CloudStrings.signInFirst) }
            return ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.signInFirst)
        }
        if let refused = error as? CloudV2MachineFlow.Refused {
            if shows { context.services.registry.refuse(refused.reason) }
            return ActionWorkFailure(refusal: refused.notFound ? .notFound : .unavailable, reason: refused.reason)
        }
        if shows { CloudPresenter.failure(error, in: window(context)) }
        return ActionWorkFailure(refusal: .unavailable, reason: CloudStrings.errorText(error))
    }

    /// Binds `id` with an availability reason and a throwing body; a thrown `not_found` stays one.
    static func bind(_ id: ActionID, _ registry: ActionRegistry, reason: @escaping @MainActor () -> String?,
                     _ body: @escaping @MainActor (ActionInvocation) throws -> Void) {
        registry.bind(id, unavailable: reason, invoke: { [weak registry] invocation in
            do { try body(invocation) } catch { registry?.refuse(thrown: error) }
        })
    }

    /// Who started the run `invocation` belongs to.
    static func origin(of invocation: ActionInvocation) -> ActionOrigin {
        ActionRunScope.current?.origin ?? invocation.origin
    }

    /// The active cmux window (sheets attach there, never to a helper panel).
    static func window(_ context: AppActionContext) -> NSWindow? { context.services.windows.active?.window }

    /// Runs work off the action; a thrown error becomes a failure toast.
    static func run(_ label: String, _ context: AppActionContext, _ work: @escaping @MainActor () async throws -> Void) {
        let logger = context.services.cloud.logger
        Task {
            do { try await work() } catch is CancellationError {
                logger.info("\(label, privacy: .public): cancelled")
            } catch {
                logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                CloudPresenter.failure(error, in: window(context))
            }
        }
    }

    /// Runs a mutation while reporting completion to action.run callers.
    static func runTracked(_ label: String, _ context: AppActionContext, _ work: @escaping @MainActor () async throws -> Void) {
        let logger = context.services.cloud.logger
        let interactive = !context.services.registry.isCapturingRefusal
        let task: ActionWork = Task { @MainActor in
            do {
                try await work()
                return nil
            } catch {
                logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                if interactive { CloudPresenter.failure(error, in: window(context)) }
                return ActionWorkFailure(log: "\(label): \(CloudStrings.errorText(error))", reason: CloudStrings.errorText(error))
            }
        }
        context.services.registry.track(task)
    }

    /// Shows `workspaceID` in the active window (or a new one).
    static func show(_ workspaceID: String, _ context: AppActionContext) {
        let windows = context.services.windows
        if let state = windows.active?.state { windows.show(workspaceID: workspaceID, in: state) } else { windows.openWindow(workspaces: [workspaceID]) }
    }

    @MainActor static func reveal(_ surface: SurfaceID, in pane: PaneModel, workspaceID: String, _ context: AppActionContext) {
        let select: (PaneController) -> Void = { controller in
            controller.selectWhenReported(surface: surface)
        }
        if let controller = context.services.paneController(for: pane) {
            select(controller)
            show(workspaceID, context)
            return
        }
        show(workspaceID, context)
        Task { @MainActor in
            // concurrency-allow: the observation task is cancelled by the bounded race below
            let mounted = await withTaskGroup(of: Bool.self) { group -> Bool in
                group.addTask { await waitForPaneController(pane, context) }
                group.addTask {
                    // wakeup-allow: one-shot mount deadline; this task is cancelled when the observation wins
                    try? await Task.sleep(for: .seconds(10))
                    return false
                }
                defer { group.cancelAll() }
                return await group.next() ?? false
            }
            if mounted, let controller = context.services.paneController(for: pane) { select(controller) }
        }
    }

    @MainActor
    private static func waitForPaneController(_ pane: PaneModel, _ context: AppActionContext) async -> Bool {
        for await ready in ObservationStream({ context.services.paneController(for: pane) != nil }) where ready {
            return true
        }
        return false
    }
}
