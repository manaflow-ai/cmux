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
                "sizes_sent": view.sizePacer.sent, "sizes_skipped": view.sizePacer.skipped, "live_pacing": view.sizePacer.pacesLiveResize,
                "preview": previewing, "preview_sealed": previewSealed]
        return state.merging(resizing.report) { mine, _ in mine }
    }

    /// Shows `build` in Preview, or ends Preview (nil). `notSealed`: the build's code is not sealed, which the strip
    /// says beside Use This Build.
    func setPreview(_ build: RemoteLayerHelperSigner?, notSealed: Bool = false) {
        preview = build
        if build != nil { previewShownAt = ProcessInfo.processInfo.systemUptime }
        view.showPreview(build != nil, notSealed: build != nil && notSealed)
    }

    /// The person's Use This Build: from now on the build gets their input.
    public func usePreviewedBuild() { setPreview(nil) }

    /// Use This Build was pressed with `event`.
    func useBuildPressed(_ event: NSEvent?) {
        if let preview { onUseBuild?(preview, event) }
    }

    /// The person pressed Add or Review on the pane's blocked card: the app asks them about the helper again.
    func askAboutBlockedHelper() {
        if case .blocked(let block) = phase { onBlocked?(block) }
    }
}
