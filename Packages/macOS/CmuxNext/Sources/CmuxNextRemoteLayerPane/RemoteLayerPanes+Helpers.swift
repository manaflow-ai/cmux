import AppKit
public import CmuxNextControl
import CmuxNextSettings
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What cmux would do with a helper's code (`remoteLayer.helpers.check`, and `remoteLayer.open` before a tab opens).
public nonisolated struct RemoteLayerHelperCheck: Sendable {
    /// The code's signer; nil when it has no valid signature.
    public var signer: RemoteLayerHelperSigner?
    /// Why it cannot be shown at all (unsigned, a script, nothing there); nil when it can.
    public var problem: String?
    /// A valid signature can still fail the source policy. Keep its metadata for helper check.
    var sourceRefusal: [String: Any]? {
        guard signer != nil, let problem else { return nil }
        return ["error": problem, "code": RemoteLayerHelperBlock.notAllowedSource.code]
    }
    public var verdict: RemoteLayerHelperVerdict?
    /// cmux's own code (this app, a DEV build's sample), by its signature (``RemoteLayerOwnCode``).
    public var own = false
    /// Whether macOS keeps the code to what its signer vouches for (``RemoteLayerCode/sealed``): an added helper without
    /// it is shown only on the person's word for each start. Nil when no signature could be read.
    public var sealed: Bool?
    /// What the code asks to use of cmux itself (``RemoteLayerCode/statedAccess``).
    public var statedAccess: ControlHelperAccess?
    /// `CMUXHelperBackground` in the signed Info.plist. cmux may start this
    /// helper before its first pane and supervise it between surfaces.
    public var background = false

    /// What the person's Add of it would let it use of cmux: what it asks for, when its code is sealed. Code that is
    /// not sealed gets none, so its card promises none.
    public var grantable: ControlHelperAccess? { problem == nil && sealed == true ? statedAccess : nil }

    /// What the person let it use, when they added it.
    public var grantedAccess: ControlHelperAccess? {
        if case .added(let entry)? = verdict { return entry.access }
        return nil
    }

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
        var reply: [String: Any] = ["added": isAdded, "changed": changed, "signed": signer != nil, "own": own, "sealed": sealed ?? NSNull(),
                                    "access_stated": statedAccess?.rawValue ?? "none", "background": background]
        if case .added(let entry)? = verdict {
            reply["access"] = grantedAccess?.rawValue ?? "none"
            reply["open_at_launch"] = sealed == true && (entry.openAtLaunch ?? background)
        }
        if let signer {
            reply["identifier"] = signer.identifier
            reply["team_id"] = signer.teamID ?? NSNull()
            reply["developer"] = signer.developer ?? NSNull()
            reply["built_here"] = signer.builtHere
            reply["path"] = signer.path
        }
        if let problem { reply["problem"] = problem }
        if let refusal = sourceRefusal { reply["code"] = refusal["code"] }
        else if let signer, !isAdded {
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
         "open_at_launch": entry.openAtLaunch ?? NSNull(), "built_here": entry.teamID == nil, "added_at": entry.addedAt.formatted(.iso8601), "access": entry.access?.rawValue ?? "none"]
    }
}

extension RemoteLayerPanes {
    /// Asks the person about `signer` on the approval card and, on Add, adds it, with what it asks to use of cmux
    /// itself: the card said so, and their one click grants it. `owner`: the tab whose pane asked
    /// (``RemoteLayerApprovalPrompt/withdraw(owner:)``).
    public func ask(_ signer: RemoteLayerHelperSigner, changed: Bool, requester: RemoteLayerApprovalRequester,
                    owner: String? = nil) async -> RemoteLayerApprovalAnswer {
        let look = await RemoteLayerHelperLook.read(path: signer.path)
        let access = await grantable(signer)
        let answer = await prompt.ask(RemoteLayerApprovalRequest(signer: signer, name: look.name, changed: changed, requester: requester,
                                                                 icon: look.iconPNG, access: access), owner: owner)
        if answer == .added { await approvals.add(signer, name: look.name, access: access) }
        return answer
    }

    /// What the person's Add of `signer` would let it use of cmux: what the code at its path asks for, when that code
    /// is still the build the card names and is sealed. Off the main thread: it reads the file's signature.
    @concurrent nonisolated func grantable(_ signer: RemoteLayerHelperSigner) async -> ControlHelperAccess? {
        guard case .success(let code) = RemoteLayerCode.file(signer.path), code.signer.identifier == signer.identifier,
              code.signer.teamID == signer.teamID, !Set(code.signer.cdhashes).isDisjoint(with: signer.cdhashes), code.sealed else { return nil }
        return code.statedAccess
    }

    /// `remoteLayer.helpers.access`: reads (`wanted` absent) or sets what the added helper `query` names may use of
    /// cmux itself. Lowering it asks nothing and holds from the helper's next request, as removing a helper does.
    ///
    /// SECURITY: raising it asks the person on cmux's card and waits for their own click; no caller's word raises
    /// it. It is never raised past what the helper's code asks for, nor for code that is not sealed.
    public func setAccess(_ query: String, to wanted: ControlHelperAccess?, read: Bool = false,
                          requester: RemoteLayerApprovalRequester) async -> [String: Any] {
        guard let entry = RemoteLayerHelperApprovals.find(query, in: await approvals.all()) else {
            return ["error": "no added helper \(query)", "code": "not_found"]
        }
        if read { return ["helper": RemoteLayerHelperApprovals.json(entry)] }
        if wanted == entry.access { return ["helper": RemoteLayerHelperApprovals.json(entry), "changed": false] }
        if let level = wanted, entry.access.map({ level > $0 }) ?? true {
            let check = await self.check(path: entry.path)
            if let refusal = check.sourceRefusal { return refusal }
            guard case .added(let current)? = check.verdict, current.id == entry.id, let signer = check.signer else {
                return ["error": "\(entry.path) is not the build you added; open it and choose Use This Build first", "code": "not_added"]
            }
            guard let stated = check.statedAccess, stated >= level else {
                return ["error": "\(entry.name) does not ask for \(level.rawValue) access (\(RemoteLayerCode.accessKey) in its Info.plist)",
                        "code": "not_stated"]
            }
            guard check.sealed == true else {
                return ["error": "\(entry.name) is not sealed, so it gets no access to cmux; sign it with codesign --options runtime",
                        "code": "not_sealed"]
            }
            let look = await RemoteLayerHelperLook.read(path: signer.path)
            let answer = await prompt.ask(RemoteLayerApprovalRequest(signer: signer, name: entry.name, changed: false, requester: requester,
                                                                     icon: look.iconPNG, access: level, widening: true))
            guard answer == .added else {
                return RemoteLayerControlMethods.refusal(answer, path: signer.path).merging(["error": "the person did not allow it"]) { $1 }
            }
        }
        guard let changed = await approvals.setAccess(entry.id, to: wanted) else { return ["error": "no added helper \(query)", "code": "not_found"] }
        // With no pane of it running, or no level left, the daemon is told now; a running pane tells it its level.
        let shown = sessions.values.contains { $0.access.standing.id == changed.id }
            || runtimes.values.contains { $0.isRunning && $0.helperID == changed.id }
        if wanted == nil || !shown { await revokeAtDaemon(changed) }
        await rereadAccess()
        return ["helper": RemoteLayerHelperApprovals.json(changed), "changed": true]
    }

    /// The terminal daemon stops answering `entry`'s helper (its level there is none until a start of it says more).
    public func revokeAtDaemon(_ entry: RemoteLayerAddedHelper) async {
        _ = await helpers.handover?.facts(entry.id, entry.name, nil, 0)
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
    func askOnce(_ signer: RemoteLayerHelperSigner, requester: RemoteLayerApprovalRequester,
                 access: ControlHelperAccess? = nil, owner: String? = nil) async -> RemoteLayerApprovalAnswer {
        let look = await RemoteLayerHelperLook.read(path: signer.path)
        return await prompt.ask(RemoteLayerApprovalRequest(signer: signer, name: look.name, changed: false, once: true, requester: requester,
                                                           icon: look.iconPNG, access: access), owner: owner)
    }

    /// What cmux would do with the helper at `path` (an app or an executable). Off the main thread.
    @concurrent public nonisolated func check(path: String) async -> RemoteLayerHelperCheck {
        let path = (path as NSString).expandingTildeInPath
        guard RemoteLayerHelperLauncher.executable(for: path) != nil else {
            return RemoteLayerHelperCheck(problem: RemoteLayerHelperLauncher.Failure.notExecutable(path).description)
        }
        let sources = await sourcePolicy.current()
        return check(RemoteLayerCode.file(path), launched: true, sources: sources)
    }

    /// What cmux would do with the helper listening at `socket`: it connects, reads the listener's code, and hangs up
    /// (the SDK's listener then waits for the next connection). Off the main thread.
    @concurrent public nonisolated func check(socket: String) async -> RemoteLayerHelperCheck {
        let socket = (socket as NSString).expandingTildeInPath
        let fd: Int32
        do { fd = try RemoteLayerHelperLauncher.connect(socket: socket) } catch { return RemoteLayerHelperCheck(problem: "\(error)") }
        defer { Darwin.close(fd) }
        let sources = await sourcePolicy.current()
        return check(RemoteLayerHelperLauncher.listenerCode(fd), launched: false, sources: sources)
    }

    private nonisolated func check(_ read: Result<RemoteLayerCode, RemoteLayerSignatureProblem>, launched: Bool,
                                   sources: RemoteLayerHelperAllowedSources) -> RemoteLayerHelperCheck {
        switch read {
        case .success(let code):
            guard code.allowed(by: sources) else {
                let failure = RemoteLayerHelperLauncher.Failure.notAllowedSource(code.signer.path)
                return RemoteLayerHelperCheck(signer: code.signer, problem: failure.description, sealed: code.sealed,
                                              statedAccess: code.statedAccess)
            }
            let own = ownCode.owns(code, launched: launched)
            var check = RemoteLayerHelperCheck(signer: code.signer, verdict: own ? nil : approvals.verdict(for: code), own: own,
                                               sealed: code.sealed, statedAccess: code.statedAccess)
            check.background = code.background
            return check
        case .failure(let problem): return RemoteLayerHelperCheck(problem: problem.description)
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
        let keys = restartTabs(showing: entry.path, helperID: entry.id)
        if keys.isEmpty { _ = await startBackground(entry) }
        return (entry, keys)
    }

    /// `remoteLayer.helpers.remove`: the helper `query` names is no longer one the person added. What it saved stays,
    /// for the day they add it again, unless `deletingData`.
    func removeHelper(_ query: String, deletingData: Bool) async -> [String: Any] {
        let missing: [String: Any] = ["error": "no added helper \(query)", "code": "not_found"]
        // The data first: when it cannot go, the helper stays in the list, where the person can ask again. A process
        // of it that still runs cannot save any more.
        if deletingData {
            guard let entry = RemoteLayerHelperApprovals.find(query, in: await approvals.all()) else { return missing }
            if let refusal = await storage.delete(RemoteLayerHelperStanding.daemonKey(entry.storageKey)) {
                return ["error": "\(entry.name) was not removed, for what it saved could not be deleted: \(refusal.message)", "code": refusal.code]
            }
        }
        guard let removed = await approvals.remove(query) else { return missing }
        // Trust only narrows: its open tabs stop showing it now (each start checks the list again).
        let stopped = restartTabs(showing: removed.path, helperID: removed.id)
        await revokeAtDaemon(removed)
        await rereadAccess()
        return ["removed": RemoteLayerHelperApprovals.json(removed), "stopped_tabs": stopped, "data": deletingData ? "deleted" : "kept"]
    }

    /// Starts each tab showing the helper at `path` again, checking it against the list anew (a removed helper's
    /// tabs then show it blocked); the tabs.
    public func restartTabs(showing path: String, helperID: String? = nil) -> [String] {
        var affected = Set(tabs(showing: path))
        for runtime in runtimes.values {
            let samePath = if case .launch(let shown, _) = runtime.source { shown == path } else { false }
            guard samePath || (helperID != nil && runtime.helperID == helperID) else { continue }
            for (key, session) in sessions where session.runtime === runtime && session.channel != nil {
                affected.insert(key)
            }
            runtime.stop()
        }
        let keys = affected.sorted()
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
            guard let self, let entry = await approvals.retrust(build), let session, session.preview == build else { return }
            if let runtime = session.runtime {
                runtime.handle?.preview = nil
                adopt(runtime, helperID: entry.id)
                for sibling in sessions.values where sibling.runtime === runtime && sibling.preview == build {
                    sibling.setPreview(nil)
                }
                // In Preview it saw nothing it had saved: it starts again with it. None of the person's input reached
                // the build so far, so nothing of theirs is lost. (One not ready yet has its storage set up for Preview too.)
                if runtime.ready == nil || runtime.ready?.storage == true { restart(runtime, once: build) } else { await runtime.refreshAccess() }
            } else { session.usePreviewedBuild() }
        }
    }

    /// Starts `runtime`'s helper again, in the tabs that show it, with the person's word for this start (`once`).
    private func restart(_ runtime: RemoteLayerHelperRuntime, once: RemoteLayerHelperSigner) {
        let shown = sessions.filter { $0.value.runtime === runtime }.map(\.key).sorted()
        runtime.stop()
        for key in shown { sessions[key]?.start(once: once) }
    }

    /// The running helper whose build the person just accepted moves to the added helper's key, so later tabs of it
    /// join this process instead of starting another. An older approved process of that helper is stopped and its tabs
    /// start again, joining the accepted build. The tabs started again.
    @discardableResult
    func adopt(_ runtime: RemoteLayerHelperRuntime, helperID: String) -> [String] {
        let key = "added:" + helperID
        runtime.helperID = helperID
        for (old, held) in runtimes where held === runtime && old != key { runtimes[old] = nil }
        guard let older = runtimes[key], older !== runtime else {
            runtimes[key] = runtime
            return []
        }
        let moved = sessions.filter { $0.value.runtime === older }.map(\.key).sorted()
        runtimes[key] = runtime
        older.stop()
        for tab in moved { sessions[tab]?.start() }
        return moved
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
        // The helper's canvas is clear: its picture is what it drew, over the pane's ground, as the pane shows it.
        let ground = session.view.pictureGround
        guard let drawn = await session.picture(), let image = await composite(drawn, over: ground),
              let png = await encoded(image) else {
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

    /// `image` over a fill of `ground`, the size of `image`: a helper's picture with what cmux draws under its pane. Off
    /// the main actor, as ``encoded(_:)``: a pane's picture can be megapixels.
    @concurrent nonisolated static func composite(_ image: CGImage, over ground: CGColor) async -> CGImage? {
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(ground)
        context.fill(rect)
        context.draw(image, in: rect)
        return context.makeImage()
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
