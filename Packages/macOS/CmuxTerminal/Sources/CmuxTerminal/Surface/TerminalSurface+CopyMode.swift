public import Foundation
public import GhosttyKit
public import CmuxTerminalCore
internal import Darwin

// MARK: - Binding actions, keyboard copy mode, selection

extension TerminalSurface {
    /// Performs a Ghostty binding action string on the runtime surface.
    ///
    /// - Returns: Whether the runtime performed or queued the action.
    @MainActor
    @discardableResult
    public func performBindingAction(_ action: String) -> Bool {
        if deferInputDuringRuntimeClipboardRead(
            estimatedBytes: action.utf8.count,
            replay: { [weak self] in
                _ = self?.performBindingAction(action)
            }
        ) {
            return true
        }
        return performBindingActionImmediately(action)
    }

    @MainActor
    private func performBindingActionImmediately(_ action: String) -> Bool {
        guard let surface = liveSurfaceForGhosttyAccess(reason: "bindingAction") else { return false }
        return withRuntimeClipboardPasteIntent {
            action.withCString { cString in
                ghostty_surface_binding_action(
                    surface,
                    cString,
                    UInt(strlen(cString))
                )
            }
        }
    }

    /// Marks a synchronous native input dispatch as a potential clipboard paste.
    ///
    /// Clipboard reads that re-enter through the active runtime callback context
    /// can claim this intent. Reads arriving independently, such as OSC 52, do
    /// not participate in paste input sequencing.
    ///
    /// - Parameter retry: Optional match for the originating paste request.
    /// - Parameter body: The native input dispatch to perform.
    /// - Returns: The value returned by `body`.
    /// - Throws: Any error thrown by `body`.
    @MainActor
    public func withRuntimeClipboardPasteIntent<Result>(
        retry: GhosttySurfaceCallbackContext.PasteRetry? = nil,
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let callbackContext = surfaceCallbackContext?
            .takeUnretainedValue() else {
            return try body()
        }
        return try callbackContext.withRuntimeClipboardPasteIntent(retry: retry, body)
    }

    /// Marks a native pointer dispatch so its clipboard writes count as copy-on-select.
    @MainActor
    public func withPointerSelectionCopyIntent<Result>(
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let callbackContext = surfaceCallbackContext?
            .takeUnretainedValue() else {
            return try body()
        }
        return try callbackContext.withPointerSelectionCopyIntent(body)
    }

    /// Marks a synchronous copy action as a user-approved clipboard write.
    ///
    /// Remote and manual mirror surfaces reject automatic OSC 52 writes, but
    /// a copy action initiated by the user must still reach the Mac clipboard.
    /// The marker is visible only to the matching runtime callback's call
    /// stack, so it cannot authorize later or unrelated remote output.
    @MainActor
    public func withUserInitiatedClipboardWriteIntent<Result>(
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let callbackContext = surfaceCallbackContext?
            .takeUnretainedValue() else {
            return try body()
        }
        return try callbackContext.withUserInitiatedClipboardWriteIntent(body)
    }

    /// Performs an internal binding action without treating it as user input.
    @MainActor
    @discardableResult
    public func performInternalBindingAction(_ action: String) -> Bool {
        fontSizeActionObservationSuppressionDepth += 1
        defer {
            fontSizeActionObservationSuppressionDepth -= 1
        }
        return performBindingActionImmediately(action)
    }

    /// Performs a user-initiated Ghostty binding action after notifying the pane host.
    ///
    /// Internal actions such as notification scroll restoration continue to use
    /// ``performBindingAction(_:)`` so they do not cancel their own pending state.
    ///
    /// - Returns: Whether the runtime performed or queued the action.
    @MainActor
    @discardableResult
    public func performExplicitInputBindingAction(_ action: String) -> Bool {
        didReceiveExplicitInput()
        return performExplicitBindingActionAfterInputNotification(action)
    }

    @MainActor
    private func performExplicitBindingActionAfterInputNotification(
        _ action: String
    ) -> Bool {
        if deferInputDuringRuntimeClipboardRead(
            estimatedBytes: action.utf8.count,
            replay: { [weak self] in
                _ = self?
                    .performExplicitBindingActionAfterInputNotification(action)
            }
        ) {
            return true
        }
        let handled = performBindingActionImmediately(action)
        if handled {
            didAcceptExplicitInput()
        }
        return handled
    }

    /// Toggles keyboard copy mode through the surface view.
    ///
    /// - Returns: Whether the view handled the toggle.
    @discardableResult
    @MainActor
    public func toggleKeyboardCopyMode() -> Bool {
        didReceiveExplicitInput()
        let handled = surfaceView.toggleKeyboardCopyMode()
        if handled {
            setKeyboardCopyModeActive(surfaceView.isKeyboardCopyModeActive)
            didAcceptExplicitInput()
        }
        return handled
    }

    /// Mirrors the view's copy-mode state and syncs the key-state indicator.
    ///
    /// Isolation note: the legacy entry accepted off-main callers with a
    /// Thread.isMainThread check + main-queue hop; every caller (the surface
    /// view's copy-mode toggle paths and this model) runs on the main actor,
    /// so the hop was dead and the method is now @MainActor.
    @MainActor
    public func setKeyboardCopyModeActive(_ active: Bool) {
        if keyboardCopyModeActive != active {
            keyboardCopyModeActive = active
        }
        paneHost.syncKeyStateIndicator(text: surfaceView.currentKeyStateIndicatorText)
    }

    /// Whether the runtime surface has an active selection.
    public func hasSelection() -> Bool {
        guard let surface = surface else { return false }
        return ghostty_surface_has_selection(surface)
    }
}
