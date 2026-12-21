import AppKit

/// cx-0q7o: an allow went to an agent daemon run on another machine that holds no person key of
/// this app for that run, so that daemon refuses it. The pane says remote approvals are
/// off there and, when the chat's machine offers it, restarts that daemon with a key of this app.
/// A peer of this Mac's daemon that has not enrolled this Mac (peer-route approvals) gets the
/// same notice, naming the peer, with Enroll this Mac. The page draws the notice in its notice slot
/// above the composer (``AgentPaneNotice``), never over the transcript.
extension AgentPaneView {
    func showRemoteApprovalsOff(_ approvals: AgentPaneRemoteApprovals?) {
        guard remoteApprovalsNotice == nil || peerApprovalsReason != nil else { return }
        hideRemoteApprovalsOff()
        let machine = approvals?.label ?? Self.remoteApprovalsThisMachine
        remoteApprovals = approvals
        // Separate button and action, not an optional (label, closure) tuple: Swift 6.3's SIL
        // lowering traps converting that tuple's closure to its @MainActor form (signal 5).
        var restart: (@MainActor (AgentPaneNotice) -> Void)?
        if approvals != nil { restart = { [weak self] notice in self?.restartWithApprovals(notice) } }
        showApprovalsNotice(title: Self.remoteApprovalsOffTitle(machine), detail: Self.remoteApprovalsOffDetail(machine),
                            button: restart == nil ? nil : Self.remoteApprovalsRestart, action: restart)
    }

    /// A Full access pick in a chat on an SSH machine the person has not granted it: the chat
    /// stays in Ask, and the notice offers the grant (local authentication on this Mac).
    func showRemoteFullAccessGrant(_ approvals: AgentPaneRemoteApprovals) {
        guard remoteApprovalsNotice == nil || peerApprovalsReason != nil, let grant = approvals.grantFullAccess else { return }
        hideRemoteApprovalsOff()
        remoteApprovals = approvals
        showApprovalsNotice(title: AgentPaneRemoteApprovals.fullAccessTitle(approvals.label),
                            detail: AgentPaneRemoteApprovals.fullAccessDetail(approvals.label),
                            button: AgentPaneRemoteApprovals.fullAccessGrant) { [weak self] notice in
            guard let self, self.remoteApprovalsNotice === notice else { return }
            notice.runApprovalsAction(in: self) { await grant() ? nil : AgentPaneRemoteApprovals.fullAccessGrantFailed }
        }
    }

    /// Peer-route approvals: a peer of this Mac's agent daemon did not count this Mac's allow.
    /// Not enrolled there: the notice names the peer and offers to enroll this Mac (`acpmux host
    /// approvals enroll`); the person then chooses Allow once again. An Always allow: the notice
    /// says only Allow once and Deny work. An allow this Mac could not sign (``AgentPanePeerApprovals``)
    /// says why, plainly, and what to do. A new reason replaces the notice; the same one keeps it (an
    /// enroll may be running); nil (a later answer counted) removes a peer notice.
    func showPeerApprovalsOff(_ reason: AgentPanePeerApprovals?) {
        guard let reason else {
            if peerApprovalsReason != nil { hideRemoteApprovalsOff() }
            return
        }
        guard peerApprovalsReason != reason else { return }
        hideRemoteApprovalsOff()
        peerApprovalsReason = reason
        switch reason {
        case .notEnrolled(let peer):
            var enroll: (@MainActor (AgentPaneNotice) -> Void)?
            if model.transport.peerApprover?.enroll != nil { enroll = { [weak self] notice in self?.enrollThisMac(notice) } }
            showApprovalsNotice(title: Self.peerApprovalsOffTitle(peer), detail: Self.peerApprovalsOffDetail,
                                button: enroll == nil ? nil : Self.peerApprovalsEnroll, action: enroll)
        case .enrolling(let peer):
            // The person's click enrolls this Mac and then answers: a status, no button.
            showApprovalsNotice(title: Self.peerApprovalsEnrollingTitle(peer), detail: Self.peerApprovalsEnrollingDetail,
                                button: nil, action: nil)
        case .enrollFailed(let peer, let failure):
            var enroll: (@MainActor (AgentPaneNotice) -> Void)?
            if model.transport.peerApprover?.enroll != nil { enroll = { [weak self] notice in self?.enrollThisMac(notice) } }
            showApprovalsNotice(title: Self.peerApprovalsOffTitle(peer), detail: Self.peerApprovalsEnrollFailed(peer, failure),
                                button: enroll == nil ? nil : Self.peerApprovalsEnroll, action: enroll)
        case .onceOnly:
            showApprovalsNotice(title: Self.peerApprovalsOnceOnly, detail: nil, button: nil, action: nil)
        case .notes:
            showApprovalsNotice(title: Self.peerApprovalsNotes, detail: nil, button: nil, action: nil)
        case .notClicked:
            showApprovalsNotice(title: Self.peerApprovalsNotClicked, detail: nil, button: nil, action: nil)
        case .noApproverKey:
            showApprovalsNotice(title: Self.peerApprovalsNoKeyTitle, detail: Self.peerApprovalsNoKeyDetail, button: nil, action: nil)
        case .notRecorded:
            showApprovalsNotice(title: Self.peerApprovalsNotRecorded, detail: nil, button: nil, action: nil)
        }
    }

    private func showApprovalsNotice(title: String, detail: String?, button: String?, action: (@MainActor (AgentPaneNotice) -> Void)?) {
        remoteApprovalsNotice = AgentPaneNotice(id: "remoteApprovals", title: title, detail: detail, button: button, action: action)
        pushPaneNotices()
    }

    #if DEBUG || CMUX_BENCH_HOOKS
    /// Debug socket (cx-kvmz T2): the notice's text lines and whether it offers the restart; nil
    /// without a notice. Reads the views a person sees, nothing else.
    public var remoteApprovalsNoticeLines: (lines: [String], restart: Bool)? {
        guard let notice = remoteApprovalsNotice else { return nil }
        return (notice.lines, notice.button != nil && notice.buttonEnabled)
    }

    /// Debug socket (cx-kvmz T2): presses the notice's restart button as a click would (the
    /// page's `pane.noticeAction`); false without an enabled button.
    public func pressRemoteApprovalsRestart() -> Bool {
        runPaneNoticeAction("remoteApprovals")
    }
    #endif

    func hideRemoteApprovalsOff() {
        let shown = remoteApprovalsNotice != nil
        remoteApprovalsNotice = nil
        remoteApprovals = nil
        peerApprovalsReason = nil
        if shown { pushPaneNotices() }
    }

    private func enrollThisMac(_ notice: AgentPaneNotice) {
        // The daemon this pane talks to now, which named the peer: a reconnect while the command
        // runs does not change where it enrolls, and a pane with no daemon enrolls nowhere.
        let named: String? = switch peerApprovalsReason {
        case .notEnrolled(let peer), .enrollFailed(let peer, _): peer
        default: nil
        }
        guard let peer = named, let approver = model.transport.peerApprover, let enroll = approver.enroll,
              remoteApprovalsNotice === notice, let socket = model.transport.acpmuxSocket else { return }
        let daemon = approver.daemon(socket: socket)
        // Enrolled: the prompt is still open there, and Allow once now counts.
        notice.runApprovalsAction(in: self) { await enroll(peer, daemon).map { Self.peerApprovalsEnrollFailed(peer, $0) } }
    }

    private func restartWithApprovals(_ notice: AgentPaneNotice) {
        guard let approvals = remoteApprovals, remoteApprovalsNotice === notice else { return }
        notice.runApprovalsAction(in: self) { await approvals.restart().map { Self.remoteApprovalsRestartFailed(approvals.label, $0) } }
    }
}

extension AgentPaneNotice {
    /// One click of an approvals notice's button: the button is off while `work` runs; then, while
    /// `view` still shows this notice, nil (done) hides it and a text turns the button back on
    /// with that text as the reason.
    func runApprovalsAction(in view: AgentPaneView, _ work: @escaping @MainActor () async -> String?) {
        buttonEnabled = false
        view.pushPaneNotices()
        // task-owner: one action per click; the notice it updates belongs to this pane
        Task { @MainActor [weak view, weak self] in
            let failure = await work()
            guard let view, let self, view.remoteApprovalsNotice === self else { return }
            guard let failure else { return view.hideRemoteApprovalsOff() }
            buttonEnabled = true
            detail = failure
            view.pushPaneNotices()
        }
    }
}
