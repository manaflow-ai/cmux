import CmuxCloud
import AppKit
import CmuxTerminal
import CmuxTerminalCore
import GhosttyKit
import os

nonisolated private let runtimeClipboardLogger = Logger(
    subsystem: Bundle.main.bundleIdentifier ?? "com.cmuxterm.app",
    category: "RuntimeClipboard"
)

extension GhosttyApp {
    static func runtimeReadClipboardCallback(
        _ userdata: UnsafeMutableRawPointer?,
        _ location: ghostty_clipboard_e,
        _ state: UnsafeMutableRawPointer?
    ) -> Bool {
        guard let callbackContext = Self.callbackContext(from: userdata) else {
            return false
        }
        // Manual mirrors are write-only remote transports. A user-configured
        // `clipboard-read = allow` must not turn an unsequenced OSC 52 read into
        // a Mac clipboard read; explicit Cmd+V/Paste dispatch is marked in the
        // callback context and remains allowed. Ordinary remote PTYs retain
        // their existing clipboard-read setting.
        guard callbackContext.allowsRuntimeClipboardRead else {
            return false
        }
        let clipboardRequestID = UInt(bitPattern: state)
        let requestSurfaceView = callbackContext.surfaceView
        let operation = TerminalImageTransferOperation()
#if DEBUG
        let clipboardReadStartedAt = ProcessInfo.processInfo.systemUptime
#endif
        guard let pasteboardReadLease = terminalPasteboard
            .reserveClipboardRead(from: location) else {
            return false
        }
        // Ghostty exposes the request kind only at confirmation. The callback
        // context instead claims a synchronous paste intent from native input;
        // independent reads such as OSC 52 remain unsequenced.
        guard let requestSurfaceAddress = callbackContext.registerRuntimeClipboardRead(
            id: clipboardRequestID,
            stateAddress: clipboardRequestID,
            operation: operation,
            surfaceView: requestSurfaceView
        ) else {
            pasteboardReadLease.finish()
            return false
        }

        // Only the synchronous paste dispatch owns this retry. Its clipboard
        // read can finish after the terminal echoes or another gesture arrives.
        let retryText = callbackContext.hasRuntimeClipboardPasteIntent && Thread.isMainThread
            ? MainActor.assumeIsolated { requestSurfaceView?.pasteRetryText }
            : nil

        let (startEvents, startContinuation) = AsyncStream.makeStream(
            of: Void.self,
            bufferingPolicy: .bufferingNewest(1)
        )
        let preparationTask = Task {
            @MainActor [weak callbackContext, weak requestSurfaceView] in
            defer { pasteboardReadLease.finish() }
            var startIterator = startEvents.makeAsyncIterator()
            guard await startIterator.next() != nil,
                  !Task.isCancelled else {
                return
            }
            guard let callbackContext else { return }
            guard let requestSurfaceView,
                  let requestTerminalSurface = callbackContext.terminalSurface,
                  requestTerminalSurface.isActiveRuntimeCallbackContext(
                    callbackContext
                  ),
                  let requestSurfaceIdentity = TerminalClipboardRequestSurfaceIdentity(
                    terminalSurface: requestTerminalSurface
                  ),
                  requestSurfaceIdentity.surfaceAddress
                    == requestSurfaceAddress else {
                callbackContext.invalidateRuntimeClipboardRequest(
                    clipboardRequestID,
                    completingNativeRequest: true,
                    deferredInputDisposition: .discard
                )
                return
            }
            guard let preparationService = requestSurfaceView
                .imageTransferPreparation else {
                runtimeClipboardLogger.warning(
                    "Clipboard read rejected: missing paste preparation service"
                )
                callbackContext.invalidateRuntimeClipboardRequest(
                    clipboardRequestID,
                    completingNativeRequest: true,
                    deferredInputDisposition: .replay
                )
                return
            }
            guard let inputAdmission = callbackContext
                .markRuntimeClipboardRequestAdmitted(
                clipboardRequestID
            ) else {
                return
            }
            let readContent = RuntimeClipboardReadContent(admission: inputAdmission)
            var overflowCleanup: () -> Void = {}

            @MainActor
            func completeClipboardRequestOnMain(with text: String) {
                callbackContext.completeRuntimeClipboardRead(
                    text,
                    readContent: readContent,
                    requestID: clipboardRequestID,
                    stateAddress: clipboardRequestID,
                    surfaceAddress: requestSurfaceAddress,
                    surfaceIdentity: requestSurfaceIdentity
                )
            }

            func completeClipboardRequest(with text: String) {
                Task { @MainActor [weak callbackContext] in
                    callbackContext?.completeRuntimeClipboardRead(
                        text,
                        readContent: readContent,
                        requestID: clipboardRequestID,
                        stateAddress: clipboardRequestID,
                        surfaceAddress: requestSurfaceAddress,
                        surfaceIdentity: requestSurfaceIdentity
                    )
                }
            }

            requestSurfaceView.beginClipboardRead(
                clipboardRequestID,
                inputAdmission: inputAdmission,
                onOverflow: {
                    _ = operation.cancel()
                    overflowCleanup()
                    completeClipboardRequestOnMain(with: "")
                }
            )

            defer { pasteboardReadLease.finish() }
            guard await pasteboardReadLease.waitUntilReady(),
                  !Task.isCancelled else {
                return
            }
#if DEBUG
            let pasteboardLeaseReadyAt = ProcessInfo.processInfo.systemUptime
#endif

            guard let pasteboard = terminalPasteboard.pasteboard(for: location) else {
                completeClipboardRequest(with: "")
                return
            }
            let pasteboardTypeDescription = (pasteboard.types ?? [])
                .map(\.rawValue)
                .joined(separator: ",")

            // A read the terminal program started never saves or uploads
            // files or images; it only gets the pasteboard's plain text.
#if DEBUG
            let preparationStartedAt = ProcessInfo.processInfo.systemUptime
#endif
            let preparationOutcome = await TerminalImageTransferPlanner
                .prepareReportingFailure(
                    pasteboard: pasteboard,
                    mode: readContent == .pasteboard ? .paste : .plainText,
                    using: preparationService
                )
            let preparedContent = preparationOutcome.content
            pasteboardReadLease.finish()

            guard !operation.isCancelled else {
                if case .fileURLs(let fileURLs) = preparedContent {
                    preparationService.cleanupTransferredTemporaryFiles(
                        .fileURLs(fileURLs)
                    )
                }
                return
            }

            guard requestSurfaceIdentity.matches(requestTerminalSurface) else {
                if case .fileURLs(let fileURLs) = preparedContent {
                    preparationService.cleanupTransferredTemporaryFiles(
                        .fileURLs(fileURLs)
                    )
                }
                completeClipboardRequest(with: "")
                return
            }

#if DEBUG
            if let failure = preparationOutcome.failure {
                let now = ProcessInfo.processInfo.systemUptime
                let leaseWaitMilliseconds = Int(
                    ((pasteboardLeaseReadyAt - clipboardReadStartedAt) * 1_000)
                        .rounded()
                )
                let preparationMilliseconds = Int(
                    ((now - preparationStartedAt) * 1_000).rounded()
                )
                cmuxDebugLog(
                    "terminal.clipboard.prepare.failure " +
                    "surface=\(callbackContext.surfaceId.uuidString.prefix(5)) " +
                    "mode=\(String(describing: readContent)) " +
                    "failure=\(String(describing: failure)) " +
                    "types=\(pasteboardTypeDescription) " +
                    "lease_wait_ms=\(leaseWaitMilliseconds) " +
                    "prepare_ms=\(preparationMilliseconds)"
                )
            }
            cmuxDebugLog(
                "terminal.clipboard.read surface=\(callbackContext.surfaceId.uuidString.prefix(5)) " +
                "types=\(pasteboardTypeDescription) " +
                "prepared=\(preparedContent.cmuxDebugDescription)"
            )
#endif

            // The beep for a timed-out worker already played in the
            // preparation service; an oversized image was silent. Both now
            // also get a brief notice over the pasting terminal.
            if let notice = TerminalPasteFailureNotice.notice(for: preparationOutcome) {
                requestTerminalSurface.hostedView.showPasteFailureNotice(notice)
            }

            switch preparedContent {
            case .reject, .rejectOversizedImage:
                completeClipboardRequest(with: "")
            case .insertText(let text):
                let isRetry = retryText?.utf8.elementsEqual(text.utf8) == true
                completeClipboardRequest(with: isRetry ? "" : text)
            case .fileURLs(let fileURLs):
                guard readContent == .pasteboard else {
                    preparedContent.cleanupTransferredTemporaryFiles(using: terminalPasteboard)
                    completeClipboardRequest(with: "")
                    return
                }
                let target = await requestTerminalSurface
                    .resolvedImageTransferTargetAsync()
                guard !operation.isCancelled,
                      requestSurfaceIdentity.matches(requestTerminalSurface) else {
                    preparedContent.cleanupTransferredTemporaryFiles(
                        using: terminalPasteboard
                    )
                    completeClipboardRequest(with: "")
                    return
                }
                let plan = TerminalImageTransferPlanner.plan(
                    fileURLs: fileURLs,
                    target: target
                )
                if case .pasteCloudImages = plan {
                    // The daemon pastes on the authenticated lease. Complete the
                    // Ghostty request empty so no Mac path enters manual I/O.
                    requestTerminalSurface.hostedView.beginImageTransferIndicator(
                        for: operation,
                        onCancel: {}
                    )
                    let task = Task { @MainActor in
                        defer {
                            requestTerminalSurface.hostedView.endImageTransferIndicator(for: operation)
                            completeClipboardRequest(with: "")
                        }
                        do {
                            try await requestTerminalSurface.pasteCloudImages(
                                fileURLs,
                                operation: operation
                            )
                        } catch is CancellationError {
                            _ = operation.cancel()
                        } catch {
                            _ = operation.finish()
                        }
                    }
                    operation.installCancellationHandler { task.cancel() }
                    return
                }

                let indicatorView = requestTerminalSurface.hostedView
                indicatorView.beginImageTransferIndicator(
                    for: operation,
                    onCancel: {
                        completeClipboardRequest(with: "")
                    }
                )
                overflowCleanup = {
                    indicatorView.endImageTransferIndicator(for: operation)
                }

                let handledByCustomUpload = Self.handleCustomPasteUploadIfMatched(
                    plan: plan,
                    operation: operation,
                    callbackContext: callbackContext,
                    surfaceIdentity: requestSurfaceIdentity,
                    indicatorView: indicatorView,
                    completeClipboardRequest: completeClipboardRequest
                )

                if !handledByCustomUpload {
                    TerminalImageTransferPlanner.execute(
                        plan: plan,
                        operation: operation,
                        uploadWorkspaceRemote: { fileURLs, operation, finish in
                            let workspace: Workspace? = MainActor.assumeIsolated {
                                guard requestSurfaceIdentity.matches(
                                    requestTerminalSurface
                                ) else { return nil }
                                return requestTerminalSurface.owningWorkspace()
                            }
                            guard let workspace else {
                                finish(.failure(NSError(domain: "cmux.remote.paste", code: 3)))
                                preparationService.cleanupTransferredTemporaryFiles(
                                    .fileURLs(fileURLs)
                                )
                                return
                            }
                            workspace.uploadDroppedFilesForRemoteTerminal(
                                fileURLs,
                                operation: operation,
                                completion: { result in
                                    finish(result)
                                    preparationService.cleanupTransferredTemporaryFiles(
                                        .fileURLs(fileURLs)
                                    )
                                }
                            )
                        },
                        uploadDetectedSSH: { session, fileURLs, operation, finish in
                            guard MainActor.assumeIsolated({
                                requestSurfaceIdentity.matches(requestTerminalSurface)
                            }) else {
                                finish(.failure(NSError(domain: "cmux.remote.paste", code: 4)))
                                preparationService.cleanupTransferredTemporaryFiles(
                                    .fileURLs(fileURLs)
                                )
                                return
                            }
                            session.uploadDroppedFiles(
                                fileURLs,
                                operation: operation,
                                completion: { result in
                                    finish(result)
                                    preparationService.cleanupTransferredTemporaryFiles(
                                        .fileURLs(fileURLs)
                                    )
                                }
                            )
                        },
                        insertText: { text in
                            MainActor.assumeIsolated {
                                indicatorView.endImageTransferIndicator(
                                    for: operation
                                )
                            }
                            completeClipboardRequest(with: text)
                        },
                        onFailure: { error in
                            // Report the failure whether or not this is still the surface
                            // the paste started on: the notification falls back to the
                            // focused workspace when the origin surface is gone. The
                            // identity check below only decides where TEXT may go.
                            MainActor.assumeIsolated {
                                indicatorView.endImageTransferIndicator(
                                    for: operation
                                )
                            }
                            if ManagedFileTransferPolicy.isRefusal(error) {
                                ManagedFileTransferPolicy.presentRefusal()
                            } else {
                                let outcome = MainActor.assumeIsolated {
                                    TerminalUploadFailureNotification.post(
                                        error: error,
                                        surfaceId: callbackContext.surfaceId
                                    )
                                }
                                if outcome == .unavailable { NSSound.beep() }
                            }
                            let shouldPresentFailure = MainActor.assumeIsolated {
                                requestSurfaceIdentity.matches(
                                    requestTerminalSurface
                                )
                            }
                            if shouldPresentFailure {
#if DEBUG
                                cmuxDebugLog(
                                    "terminal.remotePasteUpload.failed " +
                                    "surface=\(callbackContext.surfaceId.uuidString.prefix(5))"
                                )
#endif
                            }
                            completeClipboardRequest(with: "")
                        }
                    )
                }
            }
        }
        let attached = callbackContext.attachRuntimeClipboardTask(
            preparationTask,
            requestID: clipboardRequestID
        )
        let committed = attached && callbackContext
            .commitRuntimeClipboardRequest(clipboardRequestID)
        if committed {
            startContinuation.yield()
        } else {
            preparationTask.cancel()
            pasteboardReadLease.finish()
        }
        startContinuation.finish()

        return committed
    }
}
