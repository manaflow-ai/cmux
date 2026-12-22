import CmuxNextControl
import CmuxNextDesign
import Foundation

// A helper taking cmux's shortcuts (PROTOCOL.md, "cmux's shortcuts"): the person's word for it, asked and kept.
//
// SECURITY: off for every helper until the person clicks Allow on cmux's card for that one, the card `helper add`
// shows (``RemoteLayerApprovalPrompt``): only their own click answers it, it is left out of every capture, and a
// program's repeat of a declined question is refused without a card. Their word is kept in the list of helpers they
// added (the app's Keychain item), on that helper's entry, so it is theirs to take back (Stop Allowing on the pane's bar,
// `helper revoke-shortcuts`, `helper remove`) and gone with the entry. No wire message sets it, and
// `remoteLayer.helpers.allowShortcuts` only asks. Taking it back asks nothing: it only narrows.

extension RemoteLayerApprovalPrompt {
    /// The card that asks whether a helper may take cmux's shortcuts: what changes, how to get them back, where the
    /// state shows and how to turn it off again.
    static func shortcutsSpec(_ request: RemoteLayerApprovalRequest) -> CmuxDialogSpec {
        CmuxDialogSpec(
            title: RemoteLayerStrings.shortcutsTitle(request.name),
            lines: [askedLine(request.requester), RemoteLayerStrings.shortcutsChanges(request.name),
                    RemoteLayerStrings.shortcutsWayOut(key: RemoteLayerShortcutsReturnKey.symbols)],
            fields: [.code(label: RemoteLayerStrings.approvalPathLabel, text: request.signer.path)],
            buttons: [CmuxDialogButton(id: addID, title: RemoteLayerStrings.shortcutsAllow, role: .default, personOnly: true),
                      CmuxDialogButton(id: notNowID, title: RemoteLayerStrings.approvalNotNow, role: .cancel)],
            icon: request.icon,
            identifier: identifier)
    }
}

extension RemoteLayerPanes {
    /// What `remoteLayer.helpers.allowShortcuts` came to.
    public nonisolated enum ShortcutsAnswer: Sendable {
        /// The helper takes cmux's shortcuts (`already`: the person had said so before; no card showed).
        case allowed(RemoteLayerAddedHelper, already: Bool)
        /// `query` names no helper the person added.
        case notAdded
        /// Its code is not what the person added (changed, gone, unsigned) or macOS does not keep it sealed: why.
        case notSealed(RemoteLayerAddedHelper, why: String)
        /// The person did not click Allow.
        case refused(RemoteLayerAddedHelper, RemoteLayerApprovalAnswer)
        /// The person clicked Allow, but the helper was removed or became other code while the card showed: nothing kept.
        case changed(RemoteLayerAddedHelper)
    }

    /// Asks the person, on cmux's card, to let the added helper `query` names (its id, name or path) take cmux's
    /// shortcuts while its pane has the keyboard; on their Allow, keeps it. Only a helper whose code on disk is the code
    /// they added, sealed, is asked about: no other code's pane ever takes them
    /// (``RemoteLayerHelperLauncher/sealedHelper(_:)``).
    public func allowShortcuts(_ query: String, requester: RemoteLayerApprovalRequester) async -> ShortcutsAnswer {
        guard let entry = RemoteLayerHelperApprovals.find(query, in: await approvals.all()) else { return .notAdded }
        if entry.takesShortcuts == true { return .allowed(entry, already: true) }
        let check = await self.check(path: entry.path)
        guard let signer = check.signer, case .added(let found)? = check.verdict, found.id == entry.id else {
            return .notSealed(entry, why: check.problem ?? "the code at \(entry.path) is not the code you added")
        }
        guard check.sealed == true else {
            return .notSealed(entry, why: "macOS does not check the code \(entry.path) loads, so cmux cannot tell what would get the keys; "
                + "signing it with the hardened runtime (codesign --options runtime) ends that")
        }
        let look = await RemoteLayerHelperLook.read(path: entry.path)
        var request = RemoteLayerApprovalRequest(signer: signer, name: entry.name, changed: false, requester: requester, icon: look.iconPNG)
        request.shortcuts = true
        let answer = await prompt.ask(request)
        guard answer == .added else { return .refused(entry, answer) }
        guard let kept = await approvals.setTakesShortcuts(true, id: entry.id, asked: entry) else { return .changed(entry) }
        shortcutsChanged()
        return .allowed(kept, already: false)
    }

    /// Takes the person's word back for the added helper `query` names: cmux's shortcuts are cmux's in its panes from
    /// the next key. The entry and whether it had their word; nil when `query` names none.
    public func revokeShortcuts(_ query: String) async -> (helper: RemoteLayerAddedHelper, revoked: Bool)? {
        guard let entry = RemoteLayerHelperApprovals.find(query, in: await approvals.all()) else { return nil }
        let kept = await approvals.setTakesShortcuts(false, id: entry.id) ?? entry
        shortcutsChanged()
        return (kept, entry.takesShortcuts == true)
    }

    /// The person's word changed: each pane's bar shows who has the shortcuts now.
    func shortcutsChanged() {
        for session in sessions.values { session.showShortcuts() }
    }

    /// A new session reads the person's word from the app's list at each key, and its bar's Stop Allowing takes it back.
    func bindShortcuts(_ session: RemoteLayerPaneSession) {
        session.shortcuts.lets = { [approvals] in approvals.letsTakeShortcuts($0) }
        session.shortcuts.onStop = { [weak self] helper in
            // task-owner: one write of the person's choice; the bars follow once it is kept.
            Task { [weak self] in _ = await self?.revokeShortcuts(helper.id) }
        }
    }
}

extension RemoteLayerControlMethods {
    /// `remoteLayer.helpers.allowShortcuts {helper}` asks the person on cmux's card and waits for their click;
    /// `remoteLayer.helpers.revokeShortcuts {helper}` takes their word back and asks nothing.
    static func shortcutMethods(_ panes: RemoteLayerPanes, caller: @escaping @Sendable (ControlCall) async -> ControlCallerProcess?) -> [ControlMethod] {
        [
            .async("remoteLayer.helpers.allowShortcuts") { call in
                guard let query = call.params["helper"]?.stringValue else { return try answer(["error": "pass helper", "code": "invalid_params"]) }
                return try answer(shortcutsReply(await panes.allowShortcuts(query, requester: requester(await caller(call))), query: query))
            }.withDeadline(.fixed(personWait)),
            .async("remoteLayer.helpers.revokeShortcuts") { call in
                guard let query = call.params["helper"]?.stringValue else { return try answer(["error": "pass helper", "code": "invalid_params"]) }
                guard let (helper, revoked) = await panes.revokeShortcuts(query) else { return try answer(["error": "no added helper \(query)", "code": "not_found"]) }
                return try answer(["revoked": revoked, "helper": RemoteLayerHelperApprovals.json(helper)])
            },
        ]
    }

    /// The reply for ``RemoteLayerPanes/ShortcutsAnswer``: a refusal says why and carries its code.
    nonisolated static func shortcutsReply(_ answer: RemoteLayerPanes.ShortcutsAnswer, query: String) -> [String: Any] {
        switch answer {
        case .allowed(let helper, let already):
            var reply: [String: Any] = ["allowed": true, "helper": RemoteLayerHelperApprovals.json(helper)]
            if already { reply["already"] = true }
            return reply
        case .notAdded: return ["error": "no added helper \(query)", "code": "not_found", "allowed": false]
        case .notSealed(_, let why): return ["error": why, "code": "not_sealed", "allowed": false]
        case .refused(let helper, let said):
            let message = switch said {
            case .added, .declined: "the person declined to let \(helper.path) use cmux's shortcuts"
            case .declinedRecently: "the person declined this for \(helper.path) less than 2 minutes ago; cmux did not ask again"
            case .timedOut: "the person did not answer; \(helper.path) does not get cmux's shortcuts"
            case .withdrawn: "the request ended before the person answered; \(helper.path) does not get cmux's shortcuts"
            }
            return ["error": message, "code": said.code, "allowed": false]
        case .changed(let helper):
            return ["error": "\(helper.path) was removed or changed while cmux asked; ask again", "code": "changed", "allowed": false]
        }
    }
}
