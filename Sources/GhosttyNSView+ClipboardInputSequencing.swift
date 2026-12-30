import AppKit
import CmuxTerminal
import CmuxTerminalCore
import GhosttyKit

extension GhosttyNSView {
    enum ClipboardDeferredInput {
        case appKitEvent(NSEvent, retry: TerminalPasteRetry?)
        case runtimeMutation(() -> Void)
    }

    /// Claim or invalidate verification at arrival. Replaying earlier input
    /// cannot spend a newer write, and the pasteboard can change before replay.
    @discardableResult
    func recordExplicitInput(paste event: NSEvent? = nil) -> TerminalPasteRetry? {
        guard !isReplayingTerminalInput,
              let write = terminalClipboardInputSequencer.accessibilityText.beginInput(paste: event) else { return nil }
        return TerminalPasteRetry(
            write: write, changeCount: GhosttyApp.terminalPasteboard.standardClipboardChangeCount
        )
    }

    func beginClipboardRead(
        _ requestID: UInt,
        inputAdmission: RuntimeClipboardInputAdmission,
        from location: ghostty_clipboard_e,
        onOverflow: @escaping () -> Void
    ) -> TerminalPasteReceipt? {
        switch inputAdmission {
        case .unsequenced(let epoch):
            terminalClipboardInputSequencer.beginUnsequencedRequest(
                id: requestID,
                epoch: epoch
            )
            return nil
        case .reserved(let epoch):
            let receipt = terminalClipboardInputSequencer.beginReservedRequest(
                id: requestID,
                onOverflow: { [weak self] in
                    guard let self else {
                        onOverflow()
                        return
                    }
                    cancelClipboardRead(
                        requestID,
                        currentEpoch: terminalSurface?
                            .runtimeSurfaceGeneration ?? epoch,
                        deferredInputDisposition: .replay
                    )
                    onOverflow()
                }
            )
            return location == GHOSTTY_CLIPBOARD_STANDARD ? receipt : nil
        }
    }

    func clipboardReadRequiresConfirmation(
        _ requestID: UInt
    ) {
        terminalClipboardInputSequencer.requireConfirmation(
            for: requestID
        )
    }

    func performClipboardReadCompletionWhenReady(
        _ requestID: UInt,
        _ completion: @escaping () -> Void
    ) {
        terminalClipboardInputSequencer.performCompletionWhenReady(
            id: requestID,
            completion
        )
    }

    func completeClipboardRead(
        _ requestID: UInt,
        confirmed: Bool,
        onLogicalCompletion: () -> Void = {}
    ) {
        terminalClipboardInputSequencer.completeRequest(
            id: requestID,
            confirmed: confirmed,
            onLogicalCompletion: onLogicalCompletion
        ) { [weak self] deferredInput in
            self?.replayClipboardDeferredInput(deferredInput)
        }
        scheduleMouseRepairAfterClipboardDrainIfNeeded()
    }

    func cancelClipboardRead(
        _ requestID: UInt,
        currentEpoch: UInt64,
        deferredInputDisposition: RuntimeClipboardDeferredInputDisposition
    ) {
        terminalClipboardInputSequencer.cancelRequest(
            id: requestID,
            currentEpoch: currentEpoch,
            deferredInputDisposition: deferredInputDisposition
        ) { [weak self] deferredInput in
            self?.replayClipboardDeferredInput(deferredInput)
        }
        scheduleMouseRepairAfterClipboardDrainIfNeeded()
    }

    func cancelReservedClipboardRead(
        _ requestID: UInt,
        requestEpoch: UInt64,
        currentEpoch: UInt64,
        deferredInputDisposition: RuntimeClipboardDeferredInputDisposition
    ) {
        terminalClipboardInputSequencer.cancelReservedRequest(
            id: requestID,
            requestEpoch: requestEpoch,
            currentEpoch: currentEpoch,
            deferredInputDisposition: deferredInputDisposition
        ) { [weak self] deferredInput in
            self?.replayClipboardDeferredInput(deferredInput)
        }
        scheduleMouseRepairAfterClipboardDrainIfNeeded()
    }

    private func scheduleMouseRepairAfterClipboardDrainIfNeeded() {
        guard !hasClipboardInputDeferral else { return }
        reconcileGhosttyMouseButtons(reason: "clipboardInputDrained")
    }

    func routeMouseDownDuringClipboardRead(_ event: NSEvent) -> Bool {
        recordExplicitInput()
        return routeInputDuringClipboardRead(event)
    }

    func routeInputDuringClipboardRead(
        _ event: NSEvent,
        retry: TerminalPasteRetry? = nil
    ) -> Bool {
        terminalClipboardInputSequencer.shouldDefer(
            .appKitEvent(event, retry: retry),
            epoch: terminalSurface?.runtimeSurfaceGeneration ?? .max,
            discardWhenFull: event.cmuxCanDiscardDuringClipboardRead
        )
    }

    func deferRuntimeInputDuringClipboardRead(
        estimatedBytes: Int,
        replay: @escaping () -> Void
    ) -> Bool {
        terminalClipboardInputSequencer.shouldDefer(
            .runtimeMutation(replay),
            epoch: terminalSurface?.runtimeSurfaceGeneration ?? .max,
            estimatedCost: estimatedBytes
        )
    }

    func withPotentialClipboardPasteIntent<Result>(
        retry: TerminalPasteRetry? = nil,
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let terminalSurface else { return try body() }
        return try terminalClipboardInputSequencer.withPasteRetry(retry) {
            try terminalSurface.withRuntimeClipboardPasteIntent(body)
        }
    }

    func withPointerDispatchIntents<Result>(
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let terminalSurface else { return try body() }
        return try terminalSurface.withRuntimeClipboardPasteIntent {
            try terminalSurface.withPointerSelectionCopyIntent(body)
        }
    }

    private func replayClipboardDeferredInput(
        _ deferredInput: ClipboardDeferredInput
    ) {
        switch deferredInput {
        case .appKitEvent(let event, let retry):
            replayClipboardDeferredEvent(event, retry: retry)
        case .runtimeMutation(let replay):
            replay()
        }
    }

    private func replayClipboardDeferredEvent(_ event: NSEvent, retry: TerminalPasteRetry?) {
        switch event.type {
        case .keyDown:
            processTerminalKeyDown(event, retry: retry)
        case .keyUp:
            keyUp(with: event)
        case .flagsChanged:
            flagsChanged(with: event)
        case .leftMouseDown:
            mouseDown(with: event)
        case .leftMouseUp:
            mouseUp(with: event)
        case .rightMouseDown:
            rightMouseDown(with: event)
        case .rightMouseUp:
            rightMouseUp(with: event)
        case .otherMouseDown:
            otherMouseDown(with: event)
        case .otherMouseUp:
            otherMouseUp(with: event)
        case .mouseMoved:
            mouseMoved(with: event)
        case .mouseEntered:
            mouseEntered(with: event)
        case .mouseExited:
            mouseExited(with: event)
        case .leftMouseDragged:
            mouseDragged(with: event)
        case .rightMouseDragged:
            rightMouseDragged(with: event)
        case .otherMouseDragged:
            otherMouseDragged(with: event)
        case .scrollWheel:
            scrollWheel(with: event)
        default:
            assertionFailure("Unsupported clipboard-sequenced input event")
        }
    }
}

private extension NSEvent {
    var cmuxCanDiscardDuringClipboardRead: Bool {
        switch type {
        case .mouseMoved,
             .mouseEntered,
             .mouseExited,
             .leftMouseDragged,
             .rightMouseDragged,
             .otherMouseDragged,
             .scrollWheel:
            return true
        default:
            return false
        }
    }
}
