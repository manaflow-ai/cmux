import AppKit
import CmuxNextActions
import CmuxNextDaemon
import CmuxNextDesign
import Foundation

/// One result from an asynchronous remote machine action (`RemoteHandlerSupport.answer`).
struct RemoteAnswer: Sendable {
    var title: String
    var text: String
    var copyable = true
    var fields: [String: ActionResultValue] = [:]
}

/// Shared binding, window-lookup, reveal, and result presentation helpers for SSH and remote handlers.
@MainActor
enum RemoteHandlerSupport {
    /// Binds `id` on `registry` with an optional availability `reason` closure.
    static func bind(_ id: ActionID, _ registry: ActionRegistry, reason: @escaping @MainActor () -> String?,
                     run: @escaping @MainActor (ActionInvocation) throws -> Void) {
        registry.bind(id, unavailable: reason, run: run)
    }

    /// The active window, or the first visible window.
    static func window(_ context: AppActionContext) -> NSWindow? {
        context.activeWindow?.window ?? context.services.windows.controllers.compactMap(\.window).first(where: \.isVisible)
    }

    /// Effective origin of `invocation` (falls back to current run scope).
    static func origin(of invocation: ActionInvocation) -> ActionOrigin {
        ActionRunScope.current?.origin ?? invocation.origin
    }

    /// Shows `workspaceID` in the active window (or opens a window if none is open).
    static func show(_ workspaceID: String, _ context: AppActionContext) {
        _ = context.services.windows.reveal(workspaceID: workspaceID)
    }

    /// Selects and reveals `surface` in `pane` of `workspaceID`.
    static func reveal(_ surface: SurfaceID, in pane: PaneModel, workspaceID: String, _ context: AppActionContext) {
        guard let window = context.services.windows.reveal(workspaceID: workspaceID) else { return }
        if let tab = pane.tabs.first(where: { $0.surface == surface }) {
            window.state.selection.select(tab.id, in: pane.id)
        }
        window.showWorkspace(requested: workspaceID)
    }

    /// Runs an asynchronous remote action that produces a `RemoteAnswer`, returning its fields to
    /// scripted callers and presenting a toast/dialog for interactive runs.
    static func answer(_ title: String, _ invocation: ActionInvocation, _ context: AppActionContext,
                       work: @escaping @MainActor () async throws -> RemoteAnswer) {
        let registry = context.registry
        let interactive = !registry.isCapturingRefusal && origin(of: invocation) == .user
        let task: ActionResultWork = Task { @MainActor in
            do {
                let result = try await work()
                if interactive, let host = window(context) {
                    CmuxToastCenter.shared.show(CmuxToast(id: "remote-answer:\(title)", message: result.text, duration: .seconds(6)), in: host)
                }
                return .success(result.fields)
            } catch let failure as ActionFailure {
                if interactive { presentFailure(failure, in: window(context)) }
                return .failure(ActionWorkFailure(failure.message))
            } catch {
                let text = errorText(error)
                if interactive { presentFailure(error, in: window(context)) }
                return .failure(ActionWorkFailure(log: String(describing: error), reason: text))
            }
        }
        registry.track(result: task)
    }

    /// Presents a non-modal error toast or dialog in `window`.
    static func presentFailure(_ error: any Error, in window: NSWindow?) {
        guard let window else { return }
        CmuxToastCenter.shared.show(CmuxToast(id: "remote-failure", message: errorText(error), duration: .seconds(8)), in: window)
    }

    /// User-readable error message.
    static func errorText(_ error: any Error) -> String {
        if let failure = error as? ActionFailure { return failure.message }
        let description = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        return description.isEmpty ? String(describing: error) : description
    }
}
