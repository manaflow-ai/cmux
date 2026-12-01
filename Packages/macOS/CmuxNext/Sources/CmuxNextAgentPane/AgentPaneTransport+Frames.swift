import Foundation
import os
import CmuxNextCompat
import CmuxNextWakeups

/// One page frame through the relay: the off-main checks and the main-actor decisions.
extension AgentPaneTransport {
    // MARK: One page frame

    /// What the off-main work needs from the main actor: small values and thread-safe handles.
    nonisolated struct Snapshot: Sendable {
        var isFirst: Bool
        var localAppToken: String?
        /// The local daemon's unix socket. Read-only status requests use this
        /// path so the page can receive the cached peer health that the app's
        /// sidebar already reads; it is never sent to the page.
        var socketPath: String?
        var modeFields: Set<String>?
        var sessions: AcpmuxPaneSessions
        var options: AcpmuxPermissionOptions
        /// The connection is a chat on another machine (``AgentPaneTransport/remoteWire``).
        var remoteWire = false
    }

    /// What the main actor learns about a frame that needs its state: small values, never the frame.
    nonisolated struct Facts: Sendable {
        /// The connection's first frame (the main actor marks it sent).
        var isFirst = false
        var method: String?
        var pageID: String?
        /// The gesture ticket the frame carried (already stripped from it), and whether its `_meta`
        /// held anything else (R1).
        var ticket: String?
        var otherMeta = false
        /// The names of those other `_meta` keys, for the refusal's log line (never their values).
        var otherMetaKeys: [String] = []
        var pick: AgentPaneGesturePick?
        var sessionId: String?
        var needsGesture = false
        var needsPathCheck = false
        var setting: Setting?
        /// An attach of a session that is not the pane's yet (only a gesture brings it in).
        var attachSession: String?
        /// A fork or handoff from a session outside the pane's scope (it uses the click's scope
        /// credit), and the handoff it names, if any.
        var foreignSource = false
        var handoffId: String?
        /// `_acpmux/harness_enable`: the native sheet decides it (``confirmHarnessEnable(_:)``).
        var harnessEnable = false
        /// A `session/new` on this Mac: a send's gesture goes on to its first prompt (``startCredit``).
        var startsLocalSession = false

        /// No main-actor state decides this frame: it is checked, encoded and sent in one step.
        /// A prompt never is: it goes on disk first (the prompt journal) and ends its tickets and credits.
        var free: Bool {
            ticket == nil && !needsGesture && !needsPathCheck && setting == nil && attachSession == nil && !foreignSource
                && !harnessEnable && !startsLocalSession && method != "session/prompt"
        }
    }

    /// A mode or config option the frame sets (R2, P2), with the sheet's text.
    nonisolated struct Setting: Sendable {
        var sessionId: String?
        var configId: String
        var value: String?
        var asked: AgentPaneModeConfirmation
    }

    /// The decided frame, under its own lock. The main actor never reads it; the off-main stages
    /// of its step get only what the lock hands out: the encoded text, or a yes or no.
    nonisolated final class FrameBox: Sendable {
        private let frame: Mutex<[String: Any]>
        /// How many times the box parsed JSON text after it was made (RFD 0191 step 4: the page
        /// frame is parsed once, before the box; only the path check's rewrite parses again).
        private let parses = Atomic<Int>(0)

        init(_ object: sending [String: Any]) { frame = Mutex(object) }

        /// The parses counted in ``parses``, for tests and benches.
        var parseCount: Int { parses.load(ordering: .relaxed) }

        /// The frame's fresh serialization, with `id` set when given; nil when it does not encode.
        func encoded(id: Int?) -> String? {
            frame.withLock { object in
                var copy = object
                if let id { copy["id"] = id }
                return AcpmuxRequestIds.encode(copy)
            }
        }

        /// Replaces the frame with the parse of `text`; false when `text` is not one JSON object.
        func replace(withJSON text: String) -> Bool {
            parses.add(1, ordering: .relaxed)
            return frame.withLock { object in
                guard let parsed = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else { return false }
                object = parsed
                return true
            }
        }

        /// `body` over a param of the frame that is not null (a question's `answers` or
        /// `annotations`, a group's `revision`), read in place under the lock: no encode and re-parse.
        func withParam<R: Sendable>(_ key: String, _ body: @Sendable (Any?) -> R) -> R {
            frame.withLock { object in
                let value = (object["params"] as? [String: Any])?[key]
                return body(value.flatMap { $0 is NSNull ? nil : $0 })
            }
        }

        /// `body` over the frame itself, changed in place under the lock (the prompt relay's
        /// promptId): no encode and re-parse. `body` must not touch this box.
        func withFrame<R: Sendable>(_ body: @Sendable (inout [String: Any]) -> R) -> R {
            frame.withLock { object in body(&object) }
        }

        /// Frees a large frame here, off the main thread.
        func free() { frame.withLock { $0 = [:] } }

        /// A string param of the frame (after the folder check made folders canonical).
        func param(_ key: String) -> String? {
            frame.withLock { (($0["params"] as? [String: Any])?[key] as? String) }
        }

        /// Adds the decision proof (`_meta.acpmux`) of a relayed allow: the person's
        /// (`personDecision`), or this Mac's signed one-time allow for a peer's prompt
        /// (`approverDecision`, acpmux `hub/mac_approvers.rs`).
        func setDecision(nonce: String, proof: some Sendable, field: String = "personDecision") {
            setAcpmuxMeta(["decisionNonce": nonce, field: proof])
        }

        /// Whether the frame's `_meta.acpmux` has `key`.
        func hasAcpmuxMeta(_ key: String) -> Bool {
            frame.withLock { ((($0["params"] as? [String: Any])?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?[key] != nil }
        }

        /// Sets `key` of the frame's `_meta.acpmux`.
        func setAcpmuxMeta(_ key: String, _ value: some Sendable) { setAcpmuxMeta([key: value]) }

        private func setAcpmuxMeta(_ values: [String: any Sendable]) {
            frame.withLock { object in
                var params = object["params"] as? [String: Any] ?? [:]
                var meta = params["_meta"] as? [String: Any] ?? [:]
                var acpmux = meta["acpmux"] as? [String: Any] ?? [:]
                for (key, value) in values { acpmux[key] = value }
                meta["acpmux"] = acpmux
                params["_meta"] = meta
                object["params"] = params
            }
        }

        /// Sets a string param of the frame.
        func setParam(_ key: String, _ value: String) {
            frame.withLock { object in
                var params = object["params"] as? [String: Any] ?? [:]
                params[key] = value
                object["params"] = params
            }
        }
    }

    /// What one off-main pass over the line's frames did: the results of the frames it finished,
    /// in order, whether the connection's first frame went out, and the frame that waits for the
    /// main actor (if any).
    nonisolated struct Batch: Sendable {
        var outcomes: [Step] = []
        var firstSent = false
        var next: Next?
    }

    nonisolated enum Next: Sendable {
        /// The main actor decides this frame.
        case decide(Facts, FrameBox)
        /// A refused frame whose ticket the main actor spends.
        case spend(String, AcpmuxPaneMethods.Decision)
    }

    nonisolated enum Analysis: Sendable {
        /// Refused before the main actor (a ticket in it, if any, is to be spent).
        case refuse(AcpmuxPaneMethods.Decision, spend: String?)
        /// Sent already (a free frame), or the socket's error.
        case sent(AgentPaneTransportError?)
        /// The main actor decides.
        case decide(Facts, FrameBox)
        /// `_acpmux/status` is answered from the daemon's unix socket so its
        /// cached peer health survives the WebSocket's remote redaction.
        case status(pageID: String, relayID: Int, path: String)
    }

    /// Drains the send line in order. Off the main thread, one pass takes every waiting frame of the
    /// connection: the duplicate check, the one parse every rule reads, the rules that need no
    /// main-actor state, the re-encode and the send. It stops at the first frame that needs the main
    /// actor (the gesture record, the sheets, the pane's sessions), which gets only small facts.
    func drain() async {
        while !pending.isEmpty || !pendingHost.isEmpty || (sentFirst && hasPendingTrust) {
            if sentFirst, let socket, !socket.isClosed, let ids = requestIds {
                flushPendingTrust()
                if !pendingHost.isEmpty {
                    let host = pendingHost.removeFirst()
                    guard host.connection == current else {
                        host.reply?.resume(returning: .staleConnection)
                        continue
                    }
                    // A trust write must be acknowledged before any queued chat can start.
                    await sendHost(host, socket: socket, ids: ids)
                    continue
                }
            }
            guard let entry = pending.first else { break }
            guard entry.valid?() != false else {
                complete(.stop(.staleConnection))
                continue
            }
            guard !entry.frames.isEmpty else {
                finishFirst()
                continue
            }
            guard entry.connection == current, let socket, let ids = requestIds else {
                complete(.stop(.staleConnection))
                continue
            }
            var texts: [String] = []
            for waiting in pending {
                guard waiting.connection == entry.connection, texts.count < Self.framesPerPass else { break }
                if waiting !== entry && (waiting.valid != nil || entry.valid != nil) { break }
                texts += waiting.frames.prefix(Self.framesPerPass - texts.count)
            }
            // The page's first frame goes alone: the person proof is the connection's second request.
            let wasFirst = !sentFirst
            if wasFirst { texts = Array(texts.prefix(1)) }
            let snapshot = Snapshot(isFirst: !sentFirst, localAppToken: localAppToken, socketPath: socketPath, modeFields: modeFields,
                                    sessions: sessions, options: permissionOptions, remoteWire: remoteWire)
            let batch = await Self.analyze(texts, snapshot, socket: socket, ids: ids)
            await afterAnalyze?()
            if batch.firstSent {
                sentFirst = true
                localAppToken = nil
            }
            drainedBatches &+= 1
            for outcome in batch.outcomes { complete(outcome) }
            switch batch.next {
            case nil:
                break
            case .spend(let ticket, let decision):
                // B2: a ticket in a refused frame is spent all the same.
                _ = gestures.redeem(ticket, connection: entry.connection, pick: nil)
                complete(Self.refuse(decision, socket: socket))
            case .decide(let facts, let box):
                complete(await decide(facts, box, connection: entry.connection, socket: socket, ids: ids, valid: entry.valid))
            }
            if wasFirst, sentFirst {
                let relay = promptRelay
                // The proof goes out second and the line goes on: its answer is never awaited here.
                // A daemon that holds an early proof until its key lands (after an update or a cold
                // start, under load for many seconds) would otherwise hold every frame of the page
                // behind it. The app's own pane is the person's sender while it is unproven
                // (acpmux `app_pane_unproven`), so nothing the page sends meanwhile is misattributed.
                await sendPersonProof(socket: socket, ids: ids)
                // Journal replay bypasses the page send line, so it needs the same trust barrier.
                await finishTrustBeforeReplay(socket: socket, ids: ids)
                if self.socket === socket, !socket.isClosed { await relay?.resend(socket: socket, ids: ids) }
            }
        }
        draining = false
        let waiting = drainWaiters
        drainWaiters = []
        for waiter in waiting { waiter.resume() }
    }

    /// Waits until the send line is empty, as long as it keeps moving: each `quiet` window in which
    /// the line hands over at least one batch earns another, up to `limit` in all. A line slowed by a
    /// busy daemon is waited for; one that stops moving for `quiet` is not. True when it drained.
    func lineDrained(quiet: Duration, limit: Duration) async -> Bool {
        let end = ContinuousClock.now + limit
        var seen = drainedBatches
        // wakeup-allow: each pass waits on the drain's own signal, at most `quiet`; it ends at `limit` or when the line stops moving.
        while true {
            let left = ContinuousClock.now.duration(to: end)
            if await lineDrained(within: min(quiet, max(left, .zero))) { return true }
            guard drainedBatches != seen, ContinuousClock.now < end else { return false }
            seen = drainedBatches
        }
    }

    /// Waits until the send line is empty (every frame handed over before now sent or refused), at
    /// most `within`; true when it is. `sandbox.run` waits on it, so a start or open the page handed
    /// over first is counted (``AcpmuxPaneReplacements``) before the send is admitted.
    func lineDrained(within bound: Duration) async -> Bool {
        if pending.isEmpty && !draining { return true }
        // One deadline per wait: the drain resumes the waiters first, or it does; cancelled after.
        let deadline = DemandTimer(owner: "agent-pane.sandbox-run.line-drained")
        deadline.schedule(after: bound) { @MainActor [weak self] in
            guard let self else { return }
            let waiting = self.drainWaiters
            self.drainWaiters = []
            for waiter in waiting { waiter.resume() }
        }
        await withCheckedContinuation { drainWaiters.append($0) }
        deadline.cancel()
        return pending.isEmpty && !draining
    }

    /// The person proof (acpmux `hub/person.rs`, cx-fcaq), sent right after the page's first frame
    /// and before any other: the HMAC of the daemon's challenge from the `initialize` reply under
    /// this launch's key for ``socketPath``. The key itself never crosses the socket. No challenge
    /// (a remote wire, an older daemon): no proof, nothing to report.
    ///
    /// Ordered by events, never by a clock (Leo, 2026-11-22: "surely we can think of better fixes
    /// than random timing which can shift"). A daemon that says `reprove` holds a proof its key does
    /// not answer yet until the app enrolls that key, so after an update the pane proves at once
    /// under ``AcpmuxPersonKey/paneKey(for:)``:
    /// - the key not delivered to this daemon yet: the host's lookup is asked to enroll it
    ///   (``recoverPersonProof``), and its enroll resolves the pending proof;
    /// - a daemon that took another key meanwhile (``AcpmuxPersonKey/whenDelivered(socketPath:_:)``):
    ///   the pane proves that key on the same connection.
    /// Nothing reconnects and nothing is shown. An older daemon without `reprove` refuses an early
    /// proof: then the key is enrolled and the pane reconnects once (``personProofSettled``).
    /// Starts ``provePerson`` and returns once its first frame is on the socket, or once it sends
    /// none: the proof stays the connection's second request, and its answer settles off the line.
    func sendPersonProof(socket: AcpmuxPaneSocket, ids: AcpmuxRequestIds) async {
        // Ends when the proof's first frame is sent, or when provePerson ends without one.
        let (sent, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        // task-owner: one proof per connection; it ends with its answer, the re-key cap or the socket's close
        Task {
            await provePerson(socket: socket, ids: ids, sent: { signal.finish() })
            signal.finish()
        }
        for await _ in sent {}
    }

    func provePerson(socket: AcpmuxPaneSocket, ids: AcpmuxRequestIds, sent: @escaping @MainActor () -> Void = {}) async {
        guard let socketPath else { return }
        guard let challenge = await socket.personChallenge() else { return }
        guard self.socket === socket else { return }
        let connection = current
        var key = AcpmuxPersonKey.paneKey(for: socketPath)
        if challenge.reprove, AcpmuxPersonKey.deliveredKey(for: socketPath) != key, let recover = recoverPersonProof {
            // task-owner: one enroll request per unkeyed connection; it ends with the host's lookup
            // main-hop-allow: one host lookup, not frame work
            Task { @MainActor in _ = await recover() }
        }
        // Each re-key proves once more on this connection, up to the proofs acpmux takes on one
        // (`server/mod.rs` `PROVES_PER_CONNECTION`); a daemon keyed more often than that is refused.
        for _ in 0..<Self.provesPerConnection {
            guard let proof = AcpmuxPersonKey.proof(key: key, transport: .app, nonce: challenge.nonce,
                                                    connection: challenge.connection) else { return }
            let id = ids.hostID()
            personProofID = id
            let frame: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": "_acpmux/person_prove",
                                        "params": ["proof": proof]]
            guard let data = try? JSONSerialization.data(withJSONObject: frame),
                  let text = String(data: data, encoding: .utf8) else { return }
            let answer = await AcpmuxProveRace.first(
                proved: key, socketPath: challenge.reprove ? socketPath : nil,
                send: { done in
                    ids.whenResult(id) { done($0) }
                    defer { sent() }
                    if let error = socket.send(text) {
                        ids.cancel(id)
                        done(false)
                        Self.logger.error("agent pane transport: person proof not sent: \(error.rawValue, privacy: .public)")
                    }
                },
                closed: { [weak socket] in await socket?.untilClosed() })
            guard self.socket === socket, !socket.isClosed, connection == current else { return }
            switch answer {
            case let .rekeyed(next):
                Self.logger.info("agent pane transport: this daemon took a new person key; proving it on this connection")
                key = next
                continue
            case let .answered(proven):
                if personProofID == id { personProofID = nil }
                if !proven { Self.logger.error("agent pane transport: acpmux refused the person proof") }
                personProofSettled(proven, connection: connection, reprove: challenge.reprove)
                return
            }
        }
        personProofSettled(false, connection: connection, reprove: challenge.reprove)
    }

    /// acpmux's `PROVES_PER_CONNECTION`: the proofs one connection may send.
    static let provesPerConnection = 8

    /// The most frames one off-main pass takes (so a long line still yields between passes).
    static let framesPerPass = 256

    /// The next frame's result, to its send; a send whose frames are done (or stopped) is answered.
    private func complete(_ step: Step) {
        guard let entry = pending.first else { return }
        let frame = entry.frames.isEmpty ? nil : entry.frames.removeFirst()
        switch step {
        case .sent: break
        case .refused(let error):
            entry.firstError = entry.firstError ?? error
        case .stop(let error):
            entry.firstError = entry.firstError ?? error
            entry.frames.removeAll()
        }
        if entry.frames.isEmpty { finishFirst() }
    }

    private func finishFirst() {
        let entry = pending.removeFirst()
        entry.reply(entry.firstError)
    }

    /// A path check after a Send's gesture: each folder outside the roots it refuses is granted and
    /// the frame checked again, each folder once, until it passes or is refused for anything else
    /// (the home folder or above, a bad path). Bounded by the frame's own paths. Nil when `recheck`
    /// finds the connection stale.
    static func grantTypedFolders(
        _ first: Result<[String], AcpmuxPathPolicy.Refusal>,
        grant: (String) -> Void,
        recheck: () async -> Result<[String], AcpmuxPathPolicy.Refusal>?
    ) async -> Result<[String], AcpmuxPathPolicy.Refusal>? {
        var result = first
        var granted: Set<String> = []
        while case .failure(let refusal) = result, refusal.error == .pathOutsideRoots, let folder = refusal.outsidePath,
              !refusal.outsideIsHomeOrAbove, granted.insert(folder).inserted {
            grant(folder)
            guard let next = await recheck() else { return nil }
            result = next
        }
        return result
    }

    /// The frame's paths against the pane's roots and the folders the user added.
    private func checkPathsInScope(_ box: FrameBox) async -> Result<[String], AcpmuxPathPolicy.Refusal> {
        let scope = AcpmuxPathPolicy.Scope(roots: roots(), gestureRoots: gestureRoots(), fillCwd: primaryRoot(),
                                           agentHome: agentHome(), home: homeFolder, granted: addedRoots,
                                           workspaceID: workspaceID(), inheritedCwds: inheritedFolders())
        return await Self.checkPaths(box, scope: scope)
    }

    /// Whether a prompt is refused because the CLI, MCP or a script seeded it and the person has not
    /// sent it (``AgentPaneUserGestures/automationSeedWaits``). The person's own Send (`personSent`, a
    /// posted one under their grant too) ends the hold.
    private func automationSeedHolds(_ facts: Facts, personSent: @autoclosure () -> Bool) -> Bool {
        guard facts.method == "session/prompt", gestures.automationSeedWaits else { return false }
        guard personSent() || gestures.consumePosted(for: "session/prompt") else { return true }
        gestures.releaseAutomationSeed()
        return false
    }

    /// The main actor's part of one frame: small values only (the frame stays in its box).
    private func decide(_ facts: Facts, _ box: FrameBox, connection id: Int, socket: AcpmuxPaneSocket, ids: AcpmuxRequestIds, valid: (@MainActor () -> Bool)? = nil) async -> Step {
        // The pane reconnected while the frame was read off the main actor: it goes nowhere, and it
        // spends nothing, so the person's send ticket it names stays for the prompt on the next
        // connection (``AgentPaneUserGestures/carrySendTickets(to:)``).
        guard valid?() != false, id == current, self.socket === socket else { return .stop(.staleConnection) }
        // A start or open while a Sandboxed send runs is refused before it spends the gesture or
        // leaves a start credit (the count below still decides).
        if socket.refusesPageFrame(method: facts.method) {
            return Self.refuse(.refuse(.methodRefused, method: facts.method, requestID: facts.pageID), socket: socket)
        }
        // A gesture the folder check below uses: a new chat's start carries it to its first prompt.
        var startGesture = false
        if facts.needsPathCheck, !remoteWire {
            var result = await checkPathsInScope(box)
            guard id == current, self.socket === socket else { return .stop(.staleConnection) }
            // A folder outside every root that the user typed: their gesture adds it as a root, at
            // once and without a sheet (Lawrence 2026-10-07, "Remove dialogues."). A folder harness
            // never: its program comes from that folder, so outside the roots it stays refused. The
            // home folder (or above it) never by a plain click either: the pane asks about it first
            // (`workspace.useFolder`, cx-nn3e), and only that answer makes it a root.
            if case .failure(let refusal) = result, refusal.error == .pathOutsideRoots, refusal.outsidePath != nil,
               !facts.harnessEnable, !refusal.outsideIsHomeOrAbove, gestures.consume() {
                startGesture = true
                // The one gesture grants every typed folder the frame names, not only the first:
                // a new chat's Add folder… can name several (cmux#34407).
                guard let checked = await Self.grantTypedFolders(result, grant: { self.grant($0) }, recheck: {
                    let next = await self.checkPathsInScope(box)
                    return id == self.current && self.socket === socket ? next : nil
                }) else { return .stop(.staleConnection) }
                result = checked
            }
            switch result {
            case .success(let gestureRootsUsed):
                // A folder of the new tab page's scan counts only when the user picked it.
                if !gestureRootsUsed.isEmpty {
                    guard gestures.consume() else {
                        return Self.refuse(.refuse(.pathOutsideRoots, method: facts.method, requestID: facts.pageID), socket: socket)
                    }
                    startGesture = true
                    addedRoots += gestureRootsUsed.filter { !addedRoots.contains($0) }
                }
            case .failure(let refusal):
                // A folder that is gone: its path, which the page names ("The folder X no longer exists").
                let detail = refusal.reason == AgentPaneGitHubFolder.cloudOnlyReason ? AgentPaneModel.gitHubFolderCloudOnlyMessage : (refusal.detail ?? refusal.missingPath)
                return Self.refuse(.refuse(refusal.error, method: refusal.method, requestID: refusal.requestID), socket: socket, detail: detail, reason: refusal.reason)
            }
        }
        // The gesture rule: a ticket for its exact pick (R1: nothing else in `_meta`), else a live gesture.
        var ticketPick = false
        if !facts.isFirst {
            let granted: Bool
            var redeemedQuestion = false
            if let ticket = facts.ticket {
                if facts.otherMeta {
                    _ = gestures.redeem(ticket, connection: id, pick: nil)
                    let decision = Self.intentInvalid(.gestureMeta, method: facts.method, requestID: facts.pageID, session: facts.sessionId,
                                                      cause: "gesture ticket with other _meta keys \(AgentPaneRefusalLog.names(facts.otherMetaKeys))")
                    return Self.refuse(decision, socket: socket)
                }
                // B2: only set_mode, set_config_option, a prompt held for the trust answer (its
                // promptId) and a permission answer (its session, prompt and option) redeem a
                // ticket, for their exact pick, into a session of this pane. A ticket is spent even
                // when it does not match.
                let questionCredit = facts.method == "_acpmux/permission_respond" ? takeQuestionKeyCredit(ticket, connection: id) : nil
                redeemedQuestion = questionCredit.map { credit in
                    credit.intent.matches(facts.pick) && credit.target.sessionID == facts.sessionId &&
                    credit.target.permissionID == box.param("permissionId")
                } ?? false
                let redeemed = redeemedQuestion || gestures.redeem(ticket, connection: id, pick: facts.pick, sessionId: facts.sessionId)
                // A frame that needs no gesture (a Send) is never refused for a ticket that did not redeem.
                granted = (!facts.needsGesture || (redeemed && AgentPaneGestureIntent.methods[facts.method ?? ""] != nil
                    && (facts.method == "chat.fix_from_link" || facts.sessionId.map(sessions.contains) == true)))
                    && !automationSeedHolds(facts, personSent: redeemed || gestures.consumeForSend())
                ticketPick = granted
                // A prompt that goes with its own ticket spends the start's credit too, as one
                // without a ticket does: the credit never grants a later prompt (#23031).
                if granted, facts.method == "session/prompt" {
                    _ = startCredit.take(connection: id, now: gestures.uptime, lifetime: Self.startCreditLifetime)
                }
                if redeemedQuestion, let credit = questionCredit {
                    guard let before = decisions.context(session: credit.target.sessionID, permission: credit.target.permissionID), before == credit.context,
                          await credit.redeem(), id == current, self.socket === socket,
                          let after = decisions.context(session: credit.target.sessionID, permission: credit.target.permissionID), after == credit.context,
                          gestures.consumeQuestionReturn(credit.witness) else {
                        return Self.refuse(.refuse(.gestureRequired, method: facts.method, requestID: facts.pageID), socket: socket)
                    }
                }
            } else if remoteWire, facts.method == "session/new" {
                // A new chat on another machine starts only from the person's own send (cx-k21v);
                // its first prompt goes with the same gesture, after the start. A prompt a
                // person's action seeded starts it once through its seed ticket, and goes out
                // with that ticket (gap 4); a CLI, MCP or script seed has none and is refused.
                if gestures.consume() {
                    granted = true
                    startCredit.give(connection: id, at: gestures.uptime)
                } else if remoteTrustCredit.take(connection: id, now: ProcessInfo.processInfo.systemUptime,
                                                 lifetime: AgentPaneUserGestures.lifetime, dropOthers: true) == true {
                    // The person's Trust click on that machine's folder question re-runs the start
                    // it held (cx-1bhjj), as a held prompt goes after Trust on this Mac.
                    granted = true
                    startCredit.give(connection: id, at: gestures.uptime)
                } else {
                    granted = gestures.takeSeedStart()
                }
            } else {
                // The start's credit is spent by the first prompt, whatever grants it.
                let credit = facts.method == "session/prompt"
                    && startCredit.take(connection: id, now: gestures.uptime, lifetime: Self.startCreditLifetime) == true
                // A prompt spends the person's gesture however old it is (``AgentPaneUserGestures/consumeForSend()``),
                // though it needs none: the Send's key press must not pay for the agent's next gated frame.
                let sent = facts.method == "session/prompt" && gestures.consumeForSend()
                // Computer use acting as the person (``AgentPaneActAsMe``, on only by the person's own grant)
                // backs Send, Retry and Approve, nothing else (``AgentPaneUserGestures/consumePosted(for:)``).
                // The folder check above may have spent the person's one gesture on this frame (a
                // typed folder made a root): that click is this frame's, so the rule takes it as
                // given. Asking for a second one refused a Trust click on a folder outside the
                // roots with "Couldn't save that" (cmux#66062).
                granted = !automationSeedHolds(facts, personSent: sent || credit)
                    && (redeemedQuestion || !facts.needsGesture || (startGesture && AcpmuxPaneMethods.answerAllowed(facts.method, gestures)) || (AcpmuxPaneMethods.answerAllowed(facts.method, gestures)
                    && (facts.method == "session/prompt" ? gestures.consumeForSend() : gestures.consume())) || credit
                    || gestures.consumePosted(for: facts.method))
                // A new chat on this Mac needs no gesture, but its send's (or the folder pick's) goes with its first
                // prompt however long the start takes, past ``AgentPaneUserGestures/lifetime`` (hq#2569 item 5).
                // A folder pick that took the Send's gesture (``grantPicked(_:)``) gives it to this start.
                if facts.startsLocalSession, startGesture
                    || pickCredit.take(connection: id, now: gestures.uptime, lifetime: AgentPaneUserGestures.lifetime) == true
                    || gestures.consume() {
                    startCredit.give(connection: id, at: gestures.uptime)
                }
                if granted, facts.needsGesture, remoteWire, facts.method == "acp.trust.set" {
                    remoteTrustCredit.give(connection: id, at: ProcessInfo.processInfo.systemUptime)
                }
            }
            if !granted {
                gestures.noteRefused(facts.method)
                Self.logger.info("agent pane transport gesture refused method=\(facts.method ?? "-", privacy: .public) \(self.gestures.debugDescription, privacy: .public)")
                return Self.refuse(.refuse(.gestureRequired, method: facts.method, requestID: facts.pageID), socket: socket)
            }
        }
        if let refusal = fullAccessRefusal(facts, socket: socket) { return refusal }
        // P2: a config option that is not free needs the native confirmation unless the daemon says the value
        // keeps the session asking. A mode needs only the gesture rule (Lawrence 2026-10-07: no sheet for full access).
        if let setting = facts.setting, setting.asked.needsSheet {
            let answer = await webModes(setting.sessionId, setting.configId, setting.value)
            guard id == current, self.socket === socket else { return .stop(.staleConnection) }
            let asks = answer?.freeConfigIds.contains(setting.configId) == true || answer?.asks == true
            if !asks {
                let confirmed = await confirm(setting.asked)
                guard id == current, self.socket === socket else { return .stop(.staleConnection) }
                if !confirmed { return Self.refuse(.refuse(.modeNotConfirmed, method: facts.method, requestID: facts.pageID), socket: socket) }
            }
        }
        // A folder harness: the user's Enable on the native sheet, then the prompt's sha256.
        if facts.harnessEnable {
            let answer = await confirmHarnessEnable(box)
            guard id == current, self.socket === socket else { return .stop(.staleConnection) }
            if !answer.confirmed { return Self.refuse(.refuse(.harnessNotConfirmed, method: facts.method, requestID: facts.pageID), socket: socket, detail: answer.detail, reason: answer.reason) }
        }
        // cx-0q7o: an allow for a prompt of another daemon run carries the person's decision
        // proof, made here (the key never reaches the page), when this app holds that run's key.
        // Only an allow that redeemed a ticket for this very prompt and option is signed.
        if !facts.isFirst, facts.needsGesture, facts.method == "_acpmux/permission_respond" {
            // The frame's own session: `facts.sessionId` is set only for a frame with a ticket.
            let unsigned = await signRelayedAllow(box, sessionId: box.param("sessionId"), ticketPick: ticketPick)
            guard id == current, self.socket === socket else { return .stop(.staleConnection) }
            // A peer's prompt this Mac could not sign: the peer would refuse it, so it never goes;
            // the card stays answerable and the pane says why.
            if let unsigned {
                onPeerApprovalsOff?(unsigned)
                return Self.refuse(.refuse(.gestureRequired, method: facts.method, requestID: facts.pageID), socket: socket)
            }
        }
        // Peer-route approvals: a group's Allow once the person's click granted, for a peer's prompts.
        if !facts.isFirst, facts.needsGesture, facts.method == "_acpmux/permission_group_respond" {
            await signPeerGroupAllow(box)
            guard id == current, self.socket === socket else { return .stop(.staleConnection) }
        }
        // A Trust answer on another machine for the folder the person chose there by Use Home
        // Folder (a root of this pane): that machine's daemon trusts its home folder only with
        // this mark, which no page can send (known params), so one click never trusts it (cx-1bhjj).
        if remoteWire, facts.method == "acp.trust.set", let cwd = box.param("cwd"), remoteHomeChosen.contains(cwd) {
            box.setParam(RemoteAcpmuxWire.homeChosenParam, "true")
        }
        // A start or open is counted before it goes, or refused while a Sandboxed send runs.
        guard socket.sendingPageFrame(method: facts.method) else {
            return Self.refuse(.refuse(.methodRefused, method: facts.method, requestID: facts.pageID), socket: socket)
        }
        // The daemon sees only relay-owned ids; a page id is used by one request at a time.
        var relayID: Int?
        if let pageID = facts.pageID {
            let subject = facts.method == AgentPaneAgentReply.method ? box.param("sessionId") : nil
            guard let next = ids.begin(pageID: pageID, method: facts.method ?? "", subject: subject) else {
                socket.pageFrameNotSent(method: facts.method)
                return Self.refuseInFlight()
            }
            relayID = next
        }
        // A fork or handoff from a session outside the scope: the click's scope credit, used only
        // by a frame that goes out (every refusal above leaves it).
        if facts.foreignSource, !gestures.consumeScope() {
            socket.pageFrameNotSent(method: facts.method)
            if let relayID { ids.cancel(relayID) }
            Self.logger.info("agent pane transport scope refused method=\(facts.method ?? "-", privacy: .public) \(self.gestures.debugDescription, privacy: .public)")
            return Self.refuse(.refuse(.gestureRequired, method: facts.method, requestID: facts.pageID), socket: socket)
        }
        // The person's prompt is on disk before it goes, until acpmux acknowledges it.
        let relay = facts.method == "session/prompt" ? promptRelay : nil
        guard valid?() != false else {
            if let relayID { ids.cancel(relayID) }
            return .stop(.staleConnection)
        }
        let journaled = await relay?.record(box, ids: ids, relayID: relayID)
        if let relay, journaled != nil, id != current || self.socket !== socket || valid?() == false {
            socket.pageFrameNotSent(method: facts.method)
            return await relay.withdraw(journaled, relayID: relayID, ids: ids)
        }
        if facts.isFirst {
            sentFirst = true
            localAppToken = nil
        } else {
            noteSent(facts, relayID: relayID)
            // A Sign in that took the person's click opens its page too, with no second click.
            if facts.needsGesture, (facts.method == "_acpmux/agent_login/start" || facts.method == "_acpmux/account/sign_in") {
                signInPageCredit.give(connection: id, at: gestures.uptime)
            }
            // The switch's queued prompt goes out: its pick tickets end, but each other prompt
            // keeps its own send proof for the rapid-send case.
            if facts.method == "session/prompt" {
                gestures.clearTicketsKeepingPrompts(); gestures.dropSeedTicket(); startCredit.clear(); pickCredit.clear()
            }
        }
        // Whether this answer carries this Mac's signed allow, by its page id (one request at a
        // time, `ids.begin` above): its reply is read against it (`AcpmuxDecisionContexts.sent`),
        // so an unsigned one's refusal never offers to enroll.
        let answer = !facts.isFirst
            && (facts.method == "_acpmux/permission_respond" || facts.method == "_acpmux/permission_group_respond")
        if answer, let pageID = facts.pageID {
            let proved = box.hasAcpmuxMeta("approverDecision") || box.hasAcpmuxMeta("approverDecisions")
            let single = facts.method == "_acpmux/permission_respond"
            // One click, one answer (Leo, 2026-11-04): a peer that has not enrolled this Mac yet
            // gets the same signed answer again after this Mac enrolls there (``enrollThenRetry``).
            let retry = proved && single && !remoteWire && peerApprover?.enroll != nil ? box.encoded(id: nil) : nil
            decisions.sent(pageID: pageID, proved: proved, single: single, retry: retry)
        }
        let sendError: AgentPaneTransportError?
        if let valid {
            // Voice prompts are small and scoped. Recheck and enqueue synchronously on the main
            // actor so cancel cannot interleave between validity and the actual socket send.
            sendError = valid() ? Self.sendNow(box, relayID: relayID, socket: socket, ids: ids) : .staleConnection
            box.free()
        } else {
            sendError = await Self.encodeAndSend(box, relayID: relayID, socket: socket, ids: ids)
        }
        if let error = sendError {
            socket.pageFrameNotSent(method: facts.method)
            if answer, let pageID = facts.pageID { decisions.notSent(pageID: pageID) }
            if let relayID { ids.cancel(relayID) }
            await relay?.withdraw(journaled, relayID: nil, ids: ids)
            if error == .outboundOverflow { socket.close(code: 1008, reason: "outbound overflow", error: error) }
            return .stop(error)
        }
        return .sent
    }

    /// Asks the user to confirm a mode that does not ask (the native sheet); false without one.
    func confirm(_ asked: AgentPaneModeConfirmation) async -> Bool {
        guard let requestModeConfirmation else { return false }
        let gate = confirmationGate
        guard gate.open() else { return false }
        defer { gate.close() }
        return await withCheckedContinuation { continuation in
            requestModeConfirmation(asked) { continuation.resume(returning: $0) }
        }
    }

    /// Records what a sent frame starts, or opens by the user's gesture. An attach alone adds
    /// nothing: only an attach the user made (a click in the session list) brings a session in.
    /// An attach is not a grant: it uses the click's scope-add credit, one session per click, and
    /// leaves its grant credit for the prompt the same click sends. A fork or handoff from outside
    /// the scope used that credit in ``decide(_:_:connection:socket:ids:)``; its handoff is the pane's.
    func noteSent(_ facts: Facts, relayID: Int?) {
        if let session = facts.attachSession, !sessions.contains(session), gestures.consumeScope() {
            sessions.add(session)
        }
        if let method = facts.method {
            sessions.sent(method: method, id: facts.pageID, handoff: facts.handoffId, owned: facts.foreignSource)
        }
    }
}
