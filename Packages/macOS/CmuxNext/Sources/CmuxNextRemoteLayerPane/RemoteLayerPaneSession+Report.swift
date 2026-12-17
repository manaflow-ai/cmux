import AppKit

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
        let state: [String: Any] = ["phase": phaseText, "name": name, "title": tabTitle, "pid": Int(pid), "context_id": Int(contextID),
                "shown_context_id": Int(view.contextID), "starts": starts, "exits": exits, "last_error": lastError ?? "",
                "sent_seq": Int(sentSeq), "acked_seq": Int(ackedSeq), "route": source?.route ?? "", "picture_pinned_top": view.pinsPictureTop,
                "text_accepts": view.textState.accepts, "marked": view.hasMarkedText(),
                "cursor": view.cursorName, "ax_nodes": view.accessibility.count, "focused": view.window?.firstResponder === view,
                "size": [view.bounds.width, view.bounds.height], "scale": view.window?.backingScaleFactor ?? 0,
                "dark": view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua,
                "frames_seen": view.frameNudge.framesSeen, "frame_steps": view.frameNudge.steps,
                "frame_waits": view.frameNudge.waits, "frame_waits_in_live_resize": view.frameNudge.waitsInLiveResize,
                "sizes_sent": view.sizePacer.sent, "sizes_skipped": view.sizePacer.skipped, "live_pacing": view.sizePacer.pacesLiveResize,
                "preview": previewing]
        return state.merging(resizing.report) { mine, _ in mine }.merging(access.report) { mine, _ in mine }
    }

    /// Shows `build` in Preview, or ends Preview (nil).
    func setPreview(_ build: RemoteLayerHelperSigner?) {
        preview = build
        if build != nil { previewShownAt = ProcessInfo.processInfo.systemUptime }
        view.showPreview(build != nil)
    }

    /// The person's Use This Build: from now on the build gets their input, and what they let the helper use of cmux.
    public func usePreviewedBuild() {
        setPreview(nil)
        refreshAccess()
    }

    /// What the running helper may use of cmux is read again (the person changed its level, removed it, or chose Use
    /// This Build): the control socket holds it to the new level at once, and the helper is told.
    func refreshAccess() {
        let pid = pid
        guard pid > 0 else { return }
        // task-owner: one read of the helper's standing; a helper that ended or started again meanwhile drops it.
        Task { [weak self, launcher] in
            let (standing, facts) = await launcher.standing(of: pid)
            guard let self, self.pid == pid, standing != access.standing || facts != access.facts else { return }
            access.set(standing, facts: facts)
            sendState(.access(access.message))
        }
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
