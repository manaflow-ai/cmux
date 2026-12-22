import AppKit
import CmuxNextActions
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

    /// New Cloud Machine and New Cloud Workspace on Cloud v2 (``CloudV2MachineActions``).
    static func bindNewMachine(into registry: ActionRegistry, context: AppActionContext, reason: @escaping @MainActor () -> String?) {
        let services = context.services
        CloudV2MachineActions(
            api: { CloudV2MachineAPI(auth: services.cloud.auth, configuration: services.cloud.configuration) },
            defaultSize: { services.settings.map { CloudNewWorkspaceSetting().defaultMachineSize(in: $0.snapshot.root).rawValue } },
            confirm: { body in await withCheckedContinuation { done in
                CloudPresenter.confirm(CloudStrings.createConfirmTitle, body, button: CloudStrings.createConfirmButton,
                                       identifier: CloudPresenter.createConfirmIdentifier, in: window(context)) { done.resume(returning: $0) }
            } },
            show: { CloudPresenter.show($0, $1, in: window(context)) }, errorText: CloudStrings.errorText, listChanged: { services.agentTabs.cloudMachines.publishTeamChange() },
            openWorkspace: { AgentHandlers.openChatWorkspace($0, context: context, seed: $1, cloud: true) },
            log: { services.cloud.logger.error("\($0, privacy: .public)") },
            classic: { services.classicCloud(in: services.windows.active?.state).effect($0, $1) }
        ).bind(into: registry, unavailable: reason)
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
