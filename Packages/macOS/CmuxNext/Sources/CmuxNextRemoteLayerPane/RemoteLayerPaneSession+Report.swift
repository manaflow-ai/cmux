import AppKit
import Darwin

extension RemoteLayerPaneSession {
    /// State for `remoteLayer.state` (tests, the report). Never an `error` key: a reply with one is a refusal
    /// (``RemoteLayerControlMethods/answer(_:)``), so the helper's last error is `last_error`.
    public var report: [String: Any] {
        let phaseText: String = switch phase {
        case .empty: "empty"
        case .paused: "paused"
        case .starting: "starting"
        case .running: "running"
        case .notResponding: "not_responding"
        case .ended(let reason, let crashed): (crashed ? "crashed: " : "ended: ") + reason
        case .blocked(let block): "blocked: " + block.code
        }
        let previewing = preview != nil
        // Whether the build in Preview is sealed (null: none is): one that is not is asked about at each start once used.
        let previewSealed: Any = previewing ? !view.status.shownPreviewNotSealed as Any : NSNull() as Any
        let state: [String: Any] = ["phase": phaseText, "name": name, "title": tabTitle, "pid": Int(pid), "context_id": Int(contextID),
                "shown_context_id": Int(view.contextID), "starts": starts, "exits": exits, "last_error": lastError ?? "",
                "sent_seq": Int(sentSeq), "acked_seq": Int(ackedSeq), "route": source?.route ?? "", "picture_pinned_top": view.pinsPictureTop,
                "text_accepts": view.textState.accepts, "marked": view.hasMarkedText(),
                "cursor": view.cursorName, "ax_nodes": view.accessibility.count, "focused": view.window?.firstResponder === view,
                "size": [view.bounds.width, view.bounds.height], "scale": view.window?.backingScaleFactor ?? 0,
                "dark": view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                "frames_seen": view.frameNudge.framesSeen, "frame_steps": view.frameNudge.steps,
                "frame_waits": view.frameNudge.waits, "frame_waits_in_live_resize": view.frameNudge.waitsInLiveResize,
                "frames_unseen": view.frameNudge.unseen,
                "sizes_sent": view.sizePacer.sent, "sizes_skipped": view.sizePacer.skipped, "live_pacing": view.sizePacer.pacesLiveResize,
                "preview": previewing, "preview_sealed": previewSealed, "badge": badge,
                "shortcuts": shortcutsState.rawValue, "takes_shortcuts": takesShortcuts]
        return state.merging(resizing.report) { mine, _ in mine }.merging(access.report) { mine, _ in mine }
            .merging(["context_held": firstPicture.held != 0, "first_picture_timeouts": firstPicture.timedOut]) { mine, _ in mine }
    }

    /// A launch that finished after its pane moved on: its socket closes, its process is killed and reaped.
    nonisolated static func discard(_ handle: RemoteLayerHelperHandle, launcher: any RemoteLayerHelperLaunching) {
        Darwin.close(handle.fd)
        guard handle.pid > 0 else { return }
        Darwin.kill(handle.pid, SIGKILL)
        launcher.watchExit(of: handle.pid) { _ in }
    }

    /// Shows `build` in Preview, or ends Preview (nil). `notSealed`: the build's code is not sealed, which the strip
    /// says beside Use This Build.
    func setPreview(_ build: RemoteLayerHelperSigner?, notSealed: Bool = false) {
        preview = build
        if build != nil { previewShownAt = ProcessInfo.processInfo.systemUptime }
        view.showPreview(build != nil, notSealed: build != nil && notSealed)
        showShortcuts()  // a build in Preview takes no shortcuts
    }

    /// The person's Use This Build: from now on the build gets their input, and what they let the helper use of cmux.
    public func usePreviewedBuild() {
        setPreview(nil)
        refreshAccess()
    }

    /// SIGSTOP / SIGCONT to the helper (the hang check without a helper that hangs on purpose).
    public func suspendForTesting(_ suspend: Bool) {
        if pid > 0 { Darwin.kill(pid, suspend ? SIGSTOP : SIGCONT) }
    }

    /// What the running helper may use of cmux is read again (the person changed its level, removed it, or chose Use
    /// This Build): the control socket holds it to the new level at once, and the helper is told.
    func refreshAccess() {
        // task-owner: one read of the helper's standing; a helper that ended or started again meanwhile drops it.
        Task { [weak self] in await self?.readAccess() }
    }

    /// ``refreshAccess()``, done when it returns. `request`, `answer`: the helper's `accessRequest` this answers
    /// (`granted`, `declined`, `timed_out` or `refused`); the helper is then told even when nothing changed.
    func readAccess(answering request: Int? = nil, _ answer: String? = nil) async {
        if let runtime {
            await runtime.refreshAccess(answering: request, answer)
            return
        }
        let pid = pid
        if pid > 0 {
            let (standing, facts) = await launcher.standing(of: pid)
            guard self.pid == pid else { return }
            if standing != access.standing || facts != access.facts {
                access.set(standing, facts: facts)
                if request == nil { sendState(.access(access.message)) }
            }
        }
        guard let request else { return }
        var message = access.message
        (message.request, message.answer) = (request, answer)
        sendState(.access(message))
    }

    /// Use This Build was pressed with `event`.
    func useBuildPressed(_ event: NSEvent?) {
        if let preview { onUseBuild?(preview, event) }
    }

    /// The person pressed Add or Review on the pane's blocked card: the app asks them about the helper again.
    func askAboutBlockedHelper() {
        if case .blocked(let block) = phase { onBlocked?(block) }
    }
}
