import AppKit
import CmuxNextDesign
import CmuxNextPhone

/// iPhone Use's question to the person, "<Agent> wants to use <Phone>", as the app's own dialog card over the app
/// (``CmuxDialogCenter``), with Computer Use's answers: Allow Once, Allow for This Session, Always Allow This Phone,
/// Deny and Never (Always and Never only where the mode remembers answers). SECURITY: every Allow is person-only
/// (``CmuxDialogButton/personOnly``): no key, script or posted click (an agent's) answers yes. It never takes the
/// keyboard or the frontmost app from the person. A question answered elsewhere (`phone.approve`, Stop) leaves.
@MainActor
final class IPhoneUseApprovalPrompt {
    private var shown: [String: Task<Void, Never>] = [:]

    /// Follows `session`'s questions from now on.
    func follow(_ session: IPhoneUseSession) {
        // The session's closures own this prompt (strong `self`), so it lives as long as the session.
        session.present = { [weak session] question in
            // task-owner: one card per question; withdrawn (cancelled) when it is answered elsewhere.
            self.shown[question.id] = Task { [weak session] in
                let answer = await CmuxDialogCenter.shared.present(Self.spec(question), in: .app)
                guard !Task.isCancelled else { return }
                session?.answer(question.id, Self.answer(answer))
            }
        }
        session.withdraw = { id in self.shown.removeValue(forKey: id)?.cancel() }
    }

    static func answer(_ answer: CmuxDialogAnswer) -> IPhoneUseAnswer {
        answer.isDismissal ? .deny : IPhoneUseAnswer(rawValue: answer.button) ?? .deny
    }

    static func spec(_ question: IPhoneUseQuestion) -> CmuxDialogSpec {
        let agent = question.agent.name ?? IPhoneUseStrings.anAgent
        var buttons = [CmuxDialogButton(id: IPhoneUseAnswer.once.rawValue, title: IPhoneUseStrings.allowOnce, role: .default, personOnly: true),
                       CmuxDialogButton(id: IPhoneUseAnswer.session.rawValue, title: IPhoneUseStrings.allowSession, personOnly: true)]
        if question.remember {
            buttons.append(CmuxDialogButton(id: IPhoneUseAnswer.always.rawValue, title: IPhoneUseStrings.always, personOnly: true))
            buttons.append(CmuxDialogButton(id: IPhoneUseAnswer.never.rawValue, title: IPhoneUseStrings.never, role: .destructive))
        }
        buttons.append(CmuxDialogButton(id: IPhoneUseAnswer.deny.rawValue, title: IPhoneUseStrings.deny, role: .cancel))
        return CmuxDialogSpec(usesTransientMaterial: true, title: IPhoneUseStrings.title(agent: agent, phone: question.phoneName),
                              lines: [IPhoneUseStrings.body], buttons: buttons, identifier: "iphoneUse.approval", layout: .stacked)
    }
}
