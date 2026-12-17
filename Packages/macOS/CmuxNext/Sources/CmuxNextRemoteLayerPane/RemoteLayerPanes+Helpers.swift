import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What cmux would do with a helper's code (`remoteLayer.helpers.check`, and `remoteLayer.open` before a tab opens).
public nonisolated struct RemoteLayerHelperCheck: Sendable {
    /// The code's signer; nil when it has no valid signature.
    public var signer: RemoteLayerHelperSigner?
    /// Why it cannot be shown at all (unsigned, a script, nothing there); nil when it can.
    public var problem: String?
    public var verdict: RemoteLayerHelperVerdict?
    /// cmux's own code (this app, a DEV build's sample), by its signature (``RemoteLayerOwnCode``).
    public var own = false
    /// Whether macOS keeps the code to what its signer vouches for (``RemoteLayerCode/sealed``): an added helper without
    /// it is shown only on the person's word for each start. Nil when no signature could be read.
    public var sealed: Bool?

    /// A helper the person added whose code is not sealed: the card asks about each start.
    public var asksEachStart: Bool {
        guard !own, sealed == false, case .added? = verdict else { return false }
        return true
    }

    public var isAdded: Bool {
        if own { return true }
        if case .added? = verdict { return true }
        return false
    }

    public var changed: Bool {
        if case .changed? = verdict { return true }
        return false
    }

    /// The reply's fields.
    public var json: [String: Any] {
        // `own`: shown as cmux's own code, not by the person's list; its signer still says who signed it (an ad hoc
        // signature reads as signed and built here, not as no signature).
        var reply: [String: Any] = ["added": isAdded, "changed": changed, "signed": signer != nil, "own": own, "sealed": sealed ?? NSNull()]
        if let signer {
            reply["identifier"] = signer.identifier
            reply["team_id"] = signer.teamID ?? NSNull()
            reply["developer"] = signer.developer ?? NSNull()
            reply["built_here"] = signer.builtHere
            reply["path"] = signer.path
        }
        if let problem { reply["problem"] = problem }
        if let signer, !isAdded {
            reply["next"] = changed ? "cmux asks the person to show the new build" : "cmux helper add \(Self.quoted(signer.path)) asks the person to add it"
        } else if asksEachStart {
            reply["next"] = "cmux asks the person to show it each time it starts, since macOS does not check the code it loads; "
                + "signing it with the hardened runtime (codesign --options runtime), without the entitlements that turn off "
                + "library validation or allow a debugger, ends that"
        }
        return reply
    }

    /// `path` as one shell word.
    static func quoted(_ path: String) -> String {
        if path.allSatisfy({ $0.isLetter || $0.isNumber || "/._-+@:,".contains($0) }) { return path }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension RemoteLayerHelperApprovals {
    /// One added helper as `remoteLayer.helpers.list` gives it.
    public nonisolated static func json(_ entry: RemoteLayerAddedHelper) -> [String: Any] {
        ["id": entry.id, "name": entry.name, "path": entry.path, "identifier": entry.identifier, "team_id": entry.teamID ?? NSNull(),
         "built_here": entry.teamID == nil, "added_at": entry.addedAt.formatted(.iso8601)]
    }
}

extension RemoteLayerPanes {
    /// Asks the person about `signer` on the approval card and, on Add, adds it. `owner`: the tab whose pane asked
    /// (``RemoteLayerApprovalPrompt/withdraw(owner:)``).
    public func ask(_ signer: RemoteLayerHelperSigner, changed: Bool, requester: RemoteLayerApprovalRequester,
                    owner: String? = nil) async -> RemoteLayerApprovalAnswer {
        let look = await RemoteLayerHelperLook.read(path: signer.path)
        let answer = await prompt.ask(RemoteLayerApprovalRequest(signer: signer, name: look.name, changed: changed, requester: requester,
                                                                 icon: look.iconPNG), owner: owner)
        if answer == .added { await approvals.add(signer, name: look.name) }
        return answer
    }

    /// The person pressed Add or Show Once on a pane whose start was refused: cmux asks them on the card, and starts it
    /// again on Add. An added helper whose code is not sealed is asked about for this start alone: on
    /// Show Once the pane starts it again with the person's word, and the list is unchanged. The question is tab `key`'s:
    /// it leaves the card when the tab closes (``close(_:)``).
    func blocked(_ block: RemoteLayerHelperBlock, key: String, session: RemoteLayerPaneSession) {
        guard let signer = block.signer else { return }
        let onlyThisStart = if case .notSealed = block { true } else { false }
        // task-owner: the person's one question about this pane's helper; the pane starts it again on Add.
        Task { [weak self, weak session] in
            guard let self else { return }
            // Show Once holds for this start alone. An Add is the person's word for this start too, so a helper whose
            // code is not sealed asks nothing more now.
            let answer = if onlyThisStart { await askOnce(signer, requester: .person, owner: key) } else {
                await ask(signer, changed: false, requester: .person, owner: key)
            }
            guard answer == .added, let session else { return }
            session.start(once: signer)
        }
    }

    /// Asks the person on the approval card to show `signer`, a helper they added whose code is not sealed, this one
    /// time. Adds nothing.
    func askOnce(_ signer: RemoteLayerHelperSigner, requester: RemoteLayerApprovalRequester, owner: String? = nil) async
        -> RemoteLayerApprovalAnswer {
        let look = await RemoteLayerHelperLook.read(path: signer.path)
        return await prompt.ask(RemoteLayerApprovalRequest(signer: signer, name: look.name, changed: false, once: true, requester: requester,
                                                           icon: look.iconPNG), owner: owner)
    }

    /// What cmux would do with the helper at `path` (an app or an executable). Off the main thread.
    @concurrent public nonisolated func check(path: String) async -> RemoteLayerHelperCheck {
        let path = (path as NSString).expandingTildeInPath
        guard RemoteLayerHelperLauncher.executable(for: path) != nil else {
            return RemoteLayerHelperCheck(problem: RemoteLayerHelperLauncher.Failure.notExecutable(path).description)
        }
        let read = RemoteLayerCode.file(path)
        if case .success(let code) = read, ownCode.owns(code, launched: true) { return RemoteLayerHelperCheck(signer: code.signer, own: true, sealed: code.sealed) }
        return Self.check(read, approvals: approvals)
    }

    /// What cmux would do with the helper listening at `socket`: it connects, reads the listener's code, and hangs up
    /// (the SDK's listener then waits for the next connection). Off the main thread.
    @concurrent public nonisolated func check(socket: String) async -> RemoteLayerHelperCheck {
        let socket = (socket as NSString).expandingTildeInPath
        let fd: Int32
        do { fd = try RemoteLayerHelperLauncher.connect(socket: socket) } catch { return RemoteLayerHelperCheck(problem: "\(error)") }
        defer { Darwin.close(fd) }
        let read = RemoteLayerHelperLauncher.listenerCode(fd)
        // cmux's own code listening, by its signature (another cmux, ``RemoteLayerEmbeddedApp``), is shown as the
        // launcher's attach shows it: without adding, so `remoteLayer.open` asks nothing. Without the hardened runtime
        // a running cmux is code like any other, as there.
        if case .success(let code) = read, ownCode.owns(code) { return RemoteLayerHelperCheck(signer: code.signer, own: true, sealed: code.sealed) }
        return Self.check(read, approvals: approvals)
    }

    private nonisolated static func check(_ read: Result<RemoteLayerCode, RemoteLayerSignatureProblem>,
                                          approvals: RemoteLayerHelperApprovals) -> RemoteLayerHelperCheck {
        switch read {
        case .success(let code): RemoteLayerHelperCheck(signer: code.signer, verdict: approvals.verdict(for: code), sealed: code.sealed)
        case .failure(let problem): RemoteLayerHelperCheck(problem: problem.description)
        }
    }

    /// The tabs showing the helper at `path` (an added helper's), to close or start again.
    public func tabs(showing path: String) -> [String] {
        sessions.compactMap { key, session in
            guard case .launch(let shown, _)? = session.source, shown == path else { return nil }
            return key
        }.sorted()
    }

    /// `remoteLayer.helpers.reload`: the added helper `query` names was rebuilt; its open tabs start again. It trusts
    /// nothing: a new build of a helper built on this Mac starts in Preview, which none of the person's input reaches,
    /// until they choose Use This Build on it. The helper and the tabs started again; nil when `query` names none.
    public func reload(_ query: String) async -> (helper: RemoteLayerAddedHelper, restarted: [String])? {
        guard let entry = RemoteLayerHelperApprovals.find(query, in: await approvals.all()) else { return nil }
        return (entry, restartTabs(showing: entry.path))
    }

    /// Starts each tab showing the helper at `path` again, checking it against the list anew (a removed helper's
    /// tabs then show it blocked); the tabs.
    public func restartTabs(showing path: String) -> [String] {
        let keys = tabs(showing: path)
        for key in keys { sessions[key]?.start() }
        return keys
    }

    /// Use This Build, pressed with `event` on tab's Preview strip: only the person's own click (not a key, an
    /// Accessibility press or a click another process posted), begun after the strip showed, makes cmux trust the build.
    func useBuild(_ build: RemoteLayerHelperSigner, event: NSEvent?, session: RemoteLayerPaneSession) {
        guard let event, [.leftMouseDown, .leftMouseUp].contains(event.type), prompt.isPersonEvent(event),
              event.timestamp - session.previewShownAt >= NSEvent.doubleClickInterval else { return }
        // task-owner: one write of the person's choice; the strip goes once it is kept.
        Task { [weak self, weak session] in
            guard let self, await approvals.retrust(build) != nil, let session, session.preview == build else { return }
            session.usePreviewedBuild()
        }
    }

    /// `remoteLayer.tree`: the tab's mirrored accessibility nodes.
    public func tree(tab: String) -> [String: Any] {
        guard let named = self.session(named: tab) else { return ["error": "no remote layer tab \(tab)"] }
        return ["nodes": named.session.view.accessibility.treeReport, "untrusted": true]
    }

    /// `remoteLayer.shot`: what the tab's pane shows, as its helper draws it: the `snapshot` request and `picture` answer a
    /// window screenshot uses, within their limits (a PNG of at most the pane's size in pixels and 3 MiB), encoded again
    /// by cmux, so no byte of the helper's own file reaches the caller. The reply says why when there is none.
    public func shot(tab: String) async -> [String: Any] {
        guard let session = sessions[tab] else { return ["error": "no remote layer tab \(tab)", "code": "not_found"] }
        return await Self.shot(session, tab: tab)
    }

    /// ``shot(tab:)`` of `session`: the picture with the pane's size in points and its scale, or why there is none.
    static func shot(_ session: RemoteLayerPaneSession, tab: String) async -> [String: Any] {
        guard session.phase == .running else { return noPicture(tab, phase: session.report["phase"] as? String ?? "") }
        guard let image = await session.picture(), let png = await encoded(image) else {
            return noPicture(tab, phase: session.report["phase"] as? String ?? "")
        }
        return ["tab": tab, "png_base64": png, "width": image.width, "height": image.height,
                "size": [session.view.bounds.width, session.view.bounds.height], "scale": session.view.window?.backingScaleFactor ?? 0,
                "preview": session.preview != nil]
    }

    /// Why tab `tab` gave no picture: its helper is not running (`phase`), or it sent none in time.
    nonisolated static func noPicture(_ tab: String, phase: String) -> [String: Any] {
        let why = phase == "running"
            ? "its helper sent no picture within 2 seconds (an older pane SDK, a main thread too busy to draw, or a picture that "
              + "is not a PNG within the pane's size and 3 MiB)"
            : "its helper is not running (\(phase))"
        return ["error": "tab \(tab) has no picture: \(why)", "code": "no_picture", "tab": tab, "phase": phase]
    }

    /// `image` as a PNG, in base64, made off the main actor: a pane's picture can be megapixels.
    @concurrent nonisolated static func encoded(_ image: CGImage) async -> String? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? (data as Data).base64EncodedString() : nil
    }

    /// `remoteLayer.quit`: quits the tab's helper and leaves the tab, which offers to start it again.
    public func quit(tab: String) -> [String: Any] {
        guard let named = self.session(named: tab) else { return ["error": "no remote layer tab \(tab)"] }
        named.session.close()
        return report(named.key, named.session)
    }

    /// `remoteLayer.restart`: starts the tab's helper again.
    public func restart(tab: String) -> [String: Any] {
        guard let named = self.session(named: tab) else { return ["error": "no remote layer tab \(tab)"] }
        named.session.start()
        return report(named.key, named.session)
    }
}
