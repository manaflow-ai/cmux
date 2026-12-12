import AppKit
import CmuxNextDesign
import CmuxNextPhone

/// iPhone Use's question to the person, "<Agent> wants to use <Phone>", as the app's own dialog card over cmux's
/// window (``CmuxDialogCenter``), with Computer Use's answers: Allow Once, Allow for This Session, Always Allow This
/// Phone, Deny and Never (Always and Never only where the mode remembers answers). SECURITY: every Allow is
/// person-only (``CmuxDialogButton/personOnly``): no key, script or posted click (an agent's) answers yes. It never
/// takes the keyboard or the frontmost app from the person. A question answered elsewhere (`phone.approve`, Stop) leaves.
///
/// The card goes over the window in front (`window`), drawn there while another app has the keyboard. Only with no
/// window does it go app-wide (`.app`), whose panel hides while cmux is not the active app and brings cmux forward:
/// as the card's only home it stayed in the accessibility tree but was never drawn while the person worked
/// elsewhere (iphone-use-preview3, 2026-12-12), and in front it would take the person's focus.
@MainActor
final class IPhoneUseApprovalPrompt {
    private var shown: [String: Task<Void, Never>] = [:]
    private let window: @MainActor () -> NSWindow?
    private let center: CmuxDialogCenter

    /// - Parameters:
    ///   - window: the cmux window the card shows over (the app's window in front); nil when none is open.
    ///   - center: the dialog center (tests pass one with a headless host).
    init(window: @escaping @MainActor () -> NSWindow? = { nil }, center: CmuxDialogCenter = .shared) {
        self.window = window
        self.center = center
    }

    /// Where a question's card shows: over `window`, else app-wide (no window open).
    static func scope(over window: NSWindow?) -> CmuxDialogScope {
        window.map(CmuxDialogScope.window) ?? .app
    }

    /// Follows `session`'s questions from now on.
    func follow(_ session: IPhoneUseSession) {
        // The session's closures own this prompt (strong `self`), so it lives as long as the session.
        session.present = { [weak session] question in
            // task-owner: one card per question; withdrawn (cancelled) when it is answered elsewhere.
            let scope = Self.scope(over: self.window())
            self.shown[question.id] = Task { [weak session] in
                let answer = await self.center.present(Self.spec(question), in: scope)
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
