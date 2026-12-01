import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextWakeups
import os

/// What a remote action tells its caller: the title and text a person sees, and the fields a CLI or
/// MCP run gets as its result. (Moved from the Cloud handlers when Cloud machines left the app.)
struct ActionAnswer {
    var title: String
    var text: String
    var copyable = true
    var fields: [String: ActionResultValue] = [:]
}

/// How the remote (SSH) actions run their work and hand back results, moved unchanged from the
/// deleted Cloud handlers they shared them with.
@MainActor
enum ActionRuns {
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "remote")

    /// Binds a throwing handler; a thrown error is reported with `refuse`.
    static func bind(_ id: ActionID, _ registry: ActionRegistry, reason: @escaping @MainActor () -> String?,
                     _ body: @escaping @MainActor (ActionInvocation) throws -> Void) {
        registry.bind(id, unavailable: reason, invoke: { [weak registry] invocation in
            do { try body(invocation) } catch { registry?.refuse(thrown: error) }
        })
    }

    static func origin(of invocation: ActionInvocation) -> ActionOrigin {
        ActionRunScope.current?.origin ?? invocation.origin
    }

    /// The active cmux window (sheets attach there, never to a helper panel).
    static func window(_ context: AppActionContext) -> NSWindow? { context.services.windows.active?.window }

    /// Runs a mutation while reporting completion to action.run callers.
    /// Interactive callers still receive the usual failure toast.
    static func runTracked(_ label: String, _ context: AppActionContext, _ work: @escaping @MainActor () async throws -> Void) {
        let interactive = !context.services.registry.isCapturingRefusal
        let task: ActionWork = Task { @MainActor in
            do {
                try await work()
                return nil
            } catch {
                logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                if interactive { ActionPresenter.failure(error, in: window(context)) }
                return ActionWorkFailure(log: "\(label): \(RefusalStrings.describe(error))", reason: RefusalStrings.describe(error))
            }
        }
        context.services.registry.track(task)
    }

    /// Runs work whose answer someone reads. A person's run shows it in a toast. Any other run (CLI,
    /// MCP, a script, another client) gets it as the run's `result` and nothing opens on screen.
    static func answer(_ label: String, _ invocation: ActionInvocation, _ context: AppActionContext,
                       _ work: @escaping @MainActor () async throws -> ActionAnswer) {
        guard origin(of: invocation) != .user else {
            return runTracked(label, context) {
                let answer = try await work()
                ActionPresenter.show(answer.title, answer.text, copyable: answer.copyable, in: window(context))
            }
        }
        result(label, context) {
            let answer = try await work()
            logger.info("\(label, privacy: .public): \(answer.text, privacy: .private)")
            return answer.fields.merging(["text": .string(answer.text)]) { field, _ in field }
        }
    }

    /// Runs work that produces `action.run`'s `result` fields, and shows nothing. A refusal
    /// (``ActionFailure``) reaches the caller as one. A run nobody captures shows a failure as a toast.
    static func result(_ label: String, _ context: AppActionContext,
                       _ work: @escaping @MainActor () async throws -> [String: ActionResultValue]) {
        let captured = context.services.registry.isCapturingWork
        // task-owner: the work itself; the action run's answer.
        let task: ActionResultWork = Task { @MainActor in
            do {
                return .success(try await work())
            } catch let failure as ActionFailure {
                if !captured { ActionPresenter.failure(failure, in: window(context)) }
                return .failure(ActionWorkFailure(refusal: failure.isNotFound ? .notFound : .unavailable, reason: failure.message, details: failure.details))
            } catch {
                logger.error("\(label, privacy: .public) failed: \(String(describing: error), privacy: .public)")
                if !captured { ActionPresenter.failure(error, in: window(context)) }
                return .failure(ActionWorkFailure(log: "\(label): \(RefusalStrings.describe(error))", reason: RefusalStrings.describe(error)))
            }
        }
        context.services.registry.track(result: task)
    }

    /// Shows `workspaceID` in the active window (or a new one).
    static func show(_ workspaceID: String, _ context: AppActionContext) {
        let windows = context.services.windows
        if let state = windows.active?.state { windows.show(workspaceID: workspaceID, in: state) } else { windows.openWindow(workspaces: [workspaceID]) }
    }

    /// Selects `surface` in `pane` once its controller is mounted, and shows `workspaceID`.
    static func reveal(_ surface: SurfaceID, in pane: PaneModel, workspaceID: String, _ context: AppActionContext) {
        let select: (PaneController) -> Void = { controller in
            // Through the run's view-change gate (ActionRunScope).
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
                group.addTask {
                    await waitForPaneController(pane, context)
                }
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

    private static func waitForPaneController(_ pane: PaneModel, _ context: AppActionContext) async -> Bool {
        for await ready in ObservationStream({ context.services.paneController(for: pane) != nil }) where ready {
            return true
        }
        return false
    }
}

/// Action results as toasts on the active window (Lawrence 2026-10-07: results are toasts, never
/// dialogs); with no window a result is only logged. (Moved from the deleted Cloud presenter.)
@MainActor
enum ActionPresenter {
    static let resultToastID = "cloud-result"
    /// A failure's own toast: a later success replaces the last success, never the failure.
    static let failureToastID = "cloud-result.failure"

    /// Shows a result as a toast: the title and the body's first line. `copyable` text gets a Copy
    /// action that copies the whole body, and the toast stays 12 s; a `failed` one has its own id.
    static func show(_ title: String, _ body: String, copyable: Bool = false, failed: Bool = false, in window: NSWindow?) {
        let message = body.isEmpty ? title : CloudStrings.result(title, summary(body))
        let toast = CmuxToast(id: failed ? failureToastID : resultToastID, message: message, action: copyable ? CmuxToast.Action(title: CloudStrings.copy) : nil,
                              duration: .seconds(copyable ? 12 : 6))
        guard let window else { return Logger(subsystem: "com.cmuxterm.app.next", category: "remote").info("result with no window: \(title, privacy: .public)") }
        CmuxToastCenter.shared.show(toast, in: window).onAction = { copy(body) }
    }

    /// One short line: the body itself, else its first non-empty line with "…".
    static func summary(_ body: String, limit: Int = 120) -> String {
        let lines = body.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = lines.first else { return body }
        if lines.count == 1, first.count <= limit { return first }
        return String(first.prefix(limit)) + "…"
    }

    /// An error, copyable (the whole text goes to the clipboard on Copy).
    static func failure(_ error: any Error, in window: NSWindow?) {
        show(CloudStrings.failedTitle, RefusalStrings.describe(error), copyable: true, failed: true, in: window)
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
