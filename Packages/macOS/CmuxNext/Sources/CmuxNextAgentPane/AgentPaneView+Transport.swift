public import AppKit
import CmuxNextDesign
import CmuxNextPages
import WebKit

extension AgentPaneView {
    func refreshQuestionKeyBinding() {
        guard let page else { return }
        guard page.window != nil, !page.isHiddenOrHasHiddenAncestor, !page.isDrawnAway else { return }
        guard let session = model.sessionId, let connection = model.transport.connection else {
            if questionKeyBinding != nil { page.bindQuestionKeyTargets([]) { _ in } }
            questionKeyBinding = nil
            model.transport.gestures.recordQuestionReturn(false)
            return
        }
        let contexts = model.transport.decisions.questions(session: session)
        let binding = QuestionKeyBinding(connection: connection, session: session, contexts: contexts)
        let targets = contexts.keys.map {
            PageQuestionKeyTarget(sessionID: session, permissionID: $0)
        }
        // The cache describes the requested binding, not the async install's outcome. A failed
        // install or navigation can revoke the channel while native pending state is unchanged.
        guard questionKeyBinding != binding || !page.hasQuestionKeyTargets(targets) else { return }
        model.transport.gestures.recordQuestionReturn(false)
        page.bindQuestionKeyTargets([]) { _ in }
        let bound = page.bindQuestionKeyTargets(targets) { [weak self, weak page] snapshot in
            guard let self, let page else { return }
            let requestID = "question-key-" + UUID().uuidString
            guard self.model.transport.beginQuestionKeyReply(connection: connection, requestID: requestID,
                                                              target: snapshot.target) else { return }
            guard self.model.sessionId == snapshot.target.sessionID,
                  self.model.transport.connection == connection,
                  let boundContext = binding.contexts[snapshot.target.permissionID],
                  let context = self.model.transport.decisions.context(session: snapshot.target.sessionID,
                                                                                permission: snapshot.target.permissionID),
                  context == boundContext,
                  context.isQuestion, let witness = self.model.transport.gestures.questionReturnWitness,
                  let reply = try? JSONSerialization.jsonObject(with: Data(snapshot.replyJSON.utf8)) as? [String: Any],
                  let option = reply["optionId"] as? String,
                  let answers = reply["answers"] as? [String: Any] else {
                self.model.transport.rejectQuestionKeyReply(connection: connection, requestID: requestID, target: snapshot.target)
                return
            }
            let annotations = reply["annotations"] as? [String: Any]
            var params: [String: Any] = ["sessionId": snapshot.target.sessionID, "permissionId": snapshot.target.permissionID,
                                          "optionId": option, "answers": answers]
            if let annotations { params["annotations"] = annotations }
            var refusal: String?
            let intent = AgentPaneGestureIntent(gestureParams: ["intent": ["method": "_acpmux/permission_respond",
                "params": params]], refusal: &refusal)
            guard let intent else {
                AgentPaneRefusalLog.log(.gestureParse, method: "_acpmux/permission_respond", session: snapshot.target.sessionID,
                                        cause: refusal ?? "intent not parsed")
                self.model.transport.rejectQuestionKeyReply(connection: connection, requestID: requestID,
                                                             target: snapshot.target, error: .intentInvalid)
                return
            }
            self.model.transport.offerQuestionKeyCredit(target: snapshot.target, intent: intent, context: context,
                                                        connection: connection, witness: witness) {
                await page.redeemQuestionKeySnapshot(snapshot)
            }
            guard let ticket = self.model.transport.reserveGesture(intent) else {
                // Chromium has already prevented Return and the card is waiting on
                // the host's correlated promise. Revoke this witness, release the
                // isolated snapshot, and reject that promise so the card can retry.
                self.model.transport.gestures.recordQuestionReturn(false)
                self.model.transport.rejectQuestionKeyReply(connection: connection, requestID: requestID, target: snapshot.target)
                Task { @MainActor [weak page] in
                    guard let page else { return }
                    _ = await page.redeemQuestionKeySnapshot(snapshot)
                }
                return
            }
            params["_meta"] = [AcpmuxPaneMethods.gestureTicketKey: ticket]
            let request: [String: Any] = ["jsonrpc": "2.0", "id": requestID,
                                            "method": "_acpmux/permission_respond", "params": params]
            guard let text = AcpmuxRequestIds.encode(request) else {
                self.model.transport.rejectQuestionKeyReply(connection: connection, requestID: requestID,
                                                             target: snapshot.target, error: .invalidFrame)
                return
            }
            self.model.transport.submitQuestionKeyReply(connection: connection, requestID: requestID,
                                                       target: snapshot.target, frame: text)
        }
        questionKeyBinding = bound ? binding : nil
    }
    /// The pane's side of the host transport: the native sheet it asks for (a config option that is
    /// not free) and the delivery of its frames to the page.
    func installTransport() {
        refreshQuestionKeyBinding()
        // A config option that is not free (paired devices): the user confirms it natively.
        model.onConfirmMode = { [weak self] asked, answer in
            guard let self, self.isShownToPerson else { return answer(false) }
            let spec = Self.confirmationSpec(asked)
            // Pane scope: a closed pane ends the sheet as Cancel, so the app-wide gate never stays shut.
            _ = CmuxDialogCenter.shared.present(spec, in: .tab(self)) { reply in answer(reply.button == "switch") }
        }
        // A folder harness profile: the user reads acpmux's prompt and enables it natively.
        model.onConfirmHarness = { [weak self] prompt, answer in
            guard let self, self.isShownToPerson else { return answer(false) }
            _ = CmuxDialogCenter.shared.present(Self.harnessEnableSpec(prompt), in: .tab(self)) { reply in
                answer(reply.button == "enable")
            }
        }
        // The shared-data consent: the page's words on the app's dialog card. SECURITY: "agree" only on the
        // person's own click of Agree (the event in dispatch, as a native shortcut's gesture is judged), which
        // pays for one ticket for that one option set; anything else declines.
        model.onInferenceConsent = { [weak self] ask in
            guard let self, self.isShownToPerson else { return AgentPaneModel.unsupported(AgentPaneInferenceConsent.method) }
            return await withCheckedContinuation { continuation in
                _ = CmuxDialogCenter.shared.present(ask.spec, in: .tab(self)) { [weak self] reply in
                    continuation.resume(returning: AgentPaneInferenceConsent.reply(agreed: self?.inferenceConsentTicket(ask, reply)))
                }
            }
        }
        // A Cloud plan limit: the page's words on the app's dialog card. SECURITY: a paying button answers only on
        // the person's own click (the event in dispatch), which is recorded as this pane's gesture for the page's
        // one follow-up (the plan's checkout, or the credits'); anything else answers "later".
        model.onCloudLimitAsk = { [weak self] ask in
            guard let self, self.isShownToPerson else { return AgentPaneModel.unsupported(AgentPaneCloudLimitAsk.method) }
            return await withCheckedContinuation { continuation in
                _ = CmuxDialogCenter.shared.present(ask.spec, in: .tab(self)) { [weak self] reply in
                    continuation.resume(returning: AgentPaneCloudLimitAsk.reply(self?.cloudLimitChoice(reply)))
                }
            }
        }
        installReplyLinks()
        installRenderActions()
        // The host owns the acpmux socket; its frames reach the page in display-frame batches.
        let pacer = AgentPaneFramePacer(view: self)
        transportPacer = pacer
        model.transport.pacer = pacer
        // A pane nobody sees hears no other chat's row until it shows (AcpmuxPaneSocket.setAsleep).
        let transport = model.transport
        pacer.onSightChange = { [weak transport] sight in transport?.pageSight = sight }
        pacer.reportSight()
        model.transport.onOtherInstall = { [weak self] other in self?.showOtherInstallNotice(other) }
        model.transport.recoverPersonProof = { [weak self] in await self?.recoverPersonProof() ?? false }
        model.transport.onRemoteApprovalsOff = { [weak self] approvals in self?.showRemoteApprovalsOff(approvals) }
        model.transport.onPeerApprovalsOff = { [weak self] reason in self?.showPeerApprovalsOff(reason) }
        model.transport.onQuestionStateChanged = { [weak self] in
            self?.refreshQuestionKeyBinding()
            self?.refreshOtherInstallNotice()
        }
        model.onQuestionKeySessionChange = { [weak self] in
            self?.refreshQuestionKeyBinding()
            self?.refreshOtherInstallNotice()
            self?.shownPushes.onSessionChange?() // the new chat's owed work (AgentPaneOwedWork)
        }
        model.transport.deliver = { [weak self] event, done in
            guard let self else { return done() }
            if let pageEvents = self.pageEvents {
                if event.connection == self.model.transport.current {
                    pageEvents.transportDidOpen(event.connection)
                }
                // The page host's events carry no completion: the page acks the push once it applied
                // it (`transport.ack`), and the next push waits for that or the ack deadline. A slow
                // page makes the host hold and merge frames, never queue pushes behind it.
                if !pageEvents.publish(.transport(event)) {
                    // Said in the log: this close reaches the page as a clean one with no reason.
                    AgentPaneTransport.logger.notice("agent pane transport closed: the page host fell a full buffer behind connection=\(event.connection, privacy: .public)")
                    self.model.transport.close(connection: event.connection)
                }
                if let seq = event.seq, event.closed == nil {
                    self.model.transport.awaitAck(seq: seq, done)
                } else {
                    // task-owner: one completion for the pacer, on the main actor
                    Task { @MainActor in done() }
                }
            } else {
                // The completion runs once the page has run the push: WebKit calls it only after the
                // script ran in the page (or the web process ended), so it is this host's ack. A page
                // whose main thread is stuck never completes it, and the pacer holds its one push in
                // flight (AgentPaneFramePacer `inFlight`): no second push, tighter than the unacked
                // bounds the page host needs (``AgentPaneTransport/Limits/maximumUnackedBytes``).
                // One fixed body with the push as its argument: a new script text a push grew the web
                // process for good (RFD 0062). The completion, like evaluateJavaScript's, comes once it ran.
                self.webView.callAsyncJavaScript(AgentPaneTransportEvent.receiveBody, arguments: ["event": event.object],
                                                 in: nil, in: .page) { _ in done() }
            }
        }
    }

    /// Whether a dialog answer is the person's agreement: the Agree button, pressed (never a dismissal), by the
    /// person's own click now in dispatch (`event`; none, a posted one or a script's is not).
    static func isPersonsAgreement(_ reply: CmuxDialogAnswer, event: NSEvent?, sources: EventSourceProcesses) -> Bool {
        guard !reply.isDismissal, reply.button == AgentPaneInferenceConsent.agreeButton, let event else { return false }
        return AgentPanePersonInput.isPerson(event, sources: sources)
    }

    /// The paying button of a Cloud limit's dialog the person chose (``AgentPaneCloudLimitAsk``): Upgrade or the
    /// credits button, pressed (never a dismissal) by the person's own click now in dispatch. That click is recorded
    /// as this pane's gesture, for the page's follow-up to spend; anything else is nil and records nothing.
    func cloudLimitChoice(_ reply: CmuxDialogAnswer, event: NSEvent? = NSApp.currentEvent) -> String? {
        guard !reply.isDismissal,
              reply.button == AgentPaneCloudLimitAsk.upgradeButton || reply.button == AgentPaneCloudLimitAsk.creditsButton,
              let event, AgentPanePersonInput.isPerson(event, sources: eventSources) else { return nil }
        // The generic gesture, as the consent's: never the click that may answer a permission prompt.
        model.transport.gestures.record()
        return reply.button
    }

    /// The ticket of an agreement (``isPersonsAgreement(_:event:sources:)``): the click is recorded as this
    /// pane's gesture and spent at once on the one intent, so it pays for nothing else.
    func inferenceConsentTicket(_ ask: AgentPaneInferenceConsent, _ reply: CmuxDialogAnswer,
                                event: NSEvent? = NSApp.currentEvent) -> String? {
        guard Self.isPersonsAgreement(reply, event: event, sources: eventSources), let intent = ask.intent else { return nil }
        let gestures = model.transport.gestures
        gestures.record()
        let ticket = model.transport.reserveGesture(intent, personOnly: true)
        // No connection to redeem it on: the click is not left to pay for another request.
        if ticket == nil { _ = gestures.consume() }
        return ticket
    }

    /// The native sheet for `asked`: the option and the value it would take.
    static func confirmationSpec(_ asked: AgentPaneModeConfirmation) -> CmuxDialogSpec {
        let line = switch asked {
        case .option(let id, let value): confirmationOptionMessage(id: id, value: value)
        // A mode never reaches the sheet (`needsSheet`); named like an option if it did.
        case .mode(let mode): String(format: confirmOptionMessage, "mode", mode)
        }
        return CmuxDialogSpec(title: confirmModeTitle, lines: [line],
                              buttons: [.cancel(), CmuxDialogButton(id: "switch", title: confirmModeButton, role: .destructive)])
    }

    /// Formats protocol values for a native confirmation while retaining raw identifiers for logs.
    private static func confirmationOptionMessage(id: String, value: String) -> String {
        let name = switch id {
        case "fast", "fast-mode": confirmFastModeName
        default: id
        }
        let displayValue = switch value.lowercased() {
        case "true", "on": confirmOptionOn
        case "false", "off": confirmOptionOff
        default: value
        }
        return String(format: confirmOptionMessage, name, displayValue)
    }

    /// The gesture monitor's handler, on the main thread before AppKit dispatches `event`: the
    /// decision reads event-time state, once, and is never made again later.
    func monitored(_ event: NSEvent) { judge(event, eventWindow: event.window) }

    /// A key press with the page focused, or a click on the page, by the person (``AgentPanePersonInput``):
    /// the user's gesture. `eventWindow` is the event's window (tests pass it: a synthesized event cannot resolve it).
    public func judge(_ event: NSEvent, eventWindow: NSWindow?) {
        // A Chromium page has its own window, a child of the pane's.
        if let window, let eventWindow, eventWindow !== window, eventWindow.parent === window {
            return judgeChromium(event, eventWindow: eventWindow)
        }
        guard let window, eventWindow === window else {
            if event.type == .leftMouseDown { model.transport.gestures.lastJudged = "click: in another window" }
            return
        }
        let shown: NSView? = page.map { p in p.chromiumPage.flatMap { !$0.contentView.isHidden && !p.drawsInOwnWindow && $0.contentView.window === window ? $0.contentView : nil } ?? (p.showsChromium ? nil : p.webKitViewIfLoaded) } ?? webKitViewIfLoaded
        let gestures = model.transport.gestures
        switch event.type {
        case .keyDown:
            if event.isARepeat { return gestures.repeatedKey() }
            guard let shown, (window.firstResponder as? NSView)?.isDescendant(of: shown) == true, showsForInput else { return }
        default:
            guard let shown, shown.bounds.contains(shown.convert(event.locationInWindow, from: nil)) else {
                gestures.lastJudged = shown == nil ? "click: no page view in the pane's window" : "click: outside the page view"
                return
            }
            guard showsForInput else {
                gestures.lastJudged = "click: the pane is hidden or parked"
                return
            }
            guard ownsClick(at: event.locationInWindow, in: window) else {
                gestures.lastJudged = "click: another view owns the point"
                return
            }
        }
        if !model.hostTouch.marked { model.hostTouch.mark(by: event) } // `showsForInput` above: a parked page has the pane's frame too, and gets no input
        // Repeats belong to the original press, whose DOM proof may still be redeeming.
        // A new page event revokes it, even when posted input cannot grant a fresh witness.
        gestures.pageInput()
        guard AgentPanePersonInput.isPerson(event, sources: eventSources) else {
            gestures.lastJudged = "posted by pid \(event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? -1)"
            return recordPosted(event)
        }
        gestures.lastJudged = event.type == .keyDown ? "key: the person's" : "click: the person's"
        gestures.record(click: event.type != .keyDown, press: event.type != .keyDown || Self.isPressKey(event))
        if event.type == .keyDown { gestures.recordQuestionReturn(Self.isReturnKey(event)) }
        rememberLastFrameSoon() // what the person did shows in the frame a reload keeps (``AgentPaneDocumentCover``)
    }

    /// The same for an event in the Chromium page's own window (a child of the pane's window): a key
    /// while the page has the keyboard, or a click on the page.
    private func judgeChromium(_ event: NSEvent, eventWindow: NSWindow?) {
        guard page?.showsChromium == true, let eventWindow else { return }
        switch event.type {
        case .keyDown:
            // CEF can leave its child window non-key while a native file picker or attachment
            // handoff finishes. The event is still the person's physical key (checked below),
            // and the child is still this pane's page, so do not turn that brief focus transition
            // into a rejected send.
            if event.isARepeat { return model.transport.gestures.repeatedKey() }
            guard chromiumPageContains(CGPoint(x: eventWindow.frame.midX, y: eventWindow.frame.midY), eventWindow: eventWindow) else { return }
        default:
            guard chromiumPageContains(eventWindow.convertPoint(toScreen: event.locationInWindow), eventWindow: eventWindow) else { return }
        }
        // The page window's own pane, not only a pane at its place: in a paint hold a new view lies at alpha 0 over the
        // one that still shows, with its Chromium page at the same rect, and must not take the outgoing page's input.
        guard showsForInput, let window, Self.chromiumAgentPane(under: eventWindow, in: window) === self else { return }
        if !model.hostTouch.marked { model.hostTouch.mark(by: event) }
        model.transport.gestures.pageInput()
        guard AgentPanePersonInput.isPerson(event, sources: eventSources) else { return recordPosted(event) }
        model.transport.gestures.record(click: event.type != .keyDown, press: event.type != .keyDown || Self.isPressKey(event))
        if event.type == .keyDown { model.transport.gestures.recordQuestionReturn(Self.isReturnKey(event)) }
        rememberLastFrameSoon() // what the person did shows in the frame a reload keeps (``AgentPaneDocumentCover``)
    }

    /// Whether this pane shows, so input can be its own: not hidden (a parked tab's view stays in its pane, pane-sized)
    /// and not waiting drawn off screen (``AgentPageDrawnParking``).
    private var showsForInput: Bool { !isHiddenOrHasHiddenAncestor && AgentPageDrawnParking.holding(self) == nil }

    /// Whether a click at `point` (window coordinates) lands in this pane: the window's hit test, as AppKit
    /// dispatches it, ends in this view and in no other agent pane over it (a view parked under the tab shown).
    private func ownsClick(at point: CGPoint, in window: NSWindow) -> Bool {
        guard let content = window.contentView else { return false }
        var view = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
        if let bar = topBar.view, let hit = view, hit.isDescendant(of: bar) { return false }
        while let current = view, !(current is AgentPaneView) { view = current.superview }
        return view === self
    }

    /// A key press or click another process posted: a credit for Send, Retry and Approve only while
    /// Computer use can act as me is on (``AgentPaneUserGestures/recordPosted(driver:)``). The driver is
    /// named from the posting-process table, never by a system call here.
    private func recordPosted(_ event: NSEvent) {
        let gestures = model.transport.gestures
        guard gestures.actAsMe != nil else { return }
        let pid = AgentPanePersonInput.postingPID(event)
        gestures.recordPosted(driver: AgentPaneActAsMe.Driver(pid: pid, path: pid.flatMap { eventSources.path(of: $0) }))
    }

    /// Return on the main keyboard is key code 36; the numeric keypad's Enter is 76.
    private static func isReturnKey(_ event: NSEvent) -> Bool {
        event.keyCode == 36 || event.keyCode == 76
    }

    /// A key that sends or presses a focused button: Return, keypad Enter, or Space (key code 49), which activates the
    /// focused Send button from the keyboard. The press Set Up takes (``AgentPaneUserGestures/record(click:press:)``).
    static func isPressKey(_ event: NSEvent) -> Bool {
        // Shift- or Option-Return writes a new line, never a send; a modified Space types, never presses.
        let modifiers = event.modifierFlags.intersection([.shift, .option, .control, .command])
        return (isReturnKey(event) && modifiers.isDisjoint(with: [.shift, .option])) || (event.keyCode == 49 && modifiers.isEmpty)
    }
}
