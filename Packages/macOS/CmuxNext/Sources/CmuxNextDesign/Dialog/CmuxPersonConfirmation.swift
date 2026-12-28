public import AppKit
import CmuxNextWakeups

/// SECURITY: one yes-or-no card over an app window whose yes is the person's own click on it, taken by
/// ``CmuxDialogPersonClick`` with its delay, or the answer of `otherWay` (Touch ID or the login password, for a
/// person whose assistive technology presses controls). The card can come up over whatever the person does (a
/// command in a terminal asks for it), so Return, Space, an Accessibility press, a click another process posts and
/// a click aimed at what was there before it all answer nothing. Escape and Cancel answer no.
@MainActor
public final class CmuxPersonConfirmation {
    public nonisolated static let cancelID = "cancel", otherWayID = "otherWay", confirmID = "confirm"

    let panel = CmuxFloatingDialogPanel(identifier: "cmux.personConfirmation")
    private var otherWay: (@MainActor () async -> Bool)?
    private var waits: (@MainActor () -> String?)?
    private var answer: CheckedContinuation<Bool, Never>?
    private var asking: Task<Void, Never>?

    /// - Parameter isPersonEvent: whether an event is the person's own input (the app's strict HID check).
    public init(isPersonEvent: @escaping @MainActor (NSEvent) -> Bool) {
        let click = CmuxDialogPersonClick(activationDelay: { NSEvent.doubleClickInterval })
        click.isPersonEvent = isPersonEvent
        panel.personOnlyClick = click
        panel.onPersonPress = { [weak self] id in if id == Self.confirmID { self?.finish(true) } }
        panel.onHide = { [weak self] in self?.finish(false) }
        panel.ridesWithAnchor = true
    }

    /// The card's look and buttons: the yes is ``CmuxDialogButton/personOnly``, so no key presses it.
    public nonisolated static func spec(title: String, body: String, confirm: String, cancel: String, otherWay: String) -> CmuxDialogSpec {
        CmuxDialogSpec(usesTransientMaterial: true, title: title, lines: [body],
                       buttons: [CmuxDialogButton(id: cancelID, title: cancel, role: .cancel),
                                 CmuxDialogButton(id: otherWayID, title: otherWay),
                                 CmuxDialogButton(id: confirmID, title: confirm, role: .default, personOnly: true)],
                       identifier: "cmux.personConfirmation.card")
    }

    /// Shows the card over `window` and answers. `otherWay` is the other proof of the person. The end of the calling
    /// task takes the card away: a no. While one question shows, another is a no at once, so a run of clicks on
    /// one card never goes on to answer the next. `waits`: why `otherWay` cannot ask now (its question was just
    /// cancelled), which the card then says; nil when it can.
    public func ask(_ spec: CmuxDialogSpec, over window: NSWindow, waits: @escaping @MainActor () -> String? = { nil },
                    otherWay: @escaping @MainActor () async -> Bool) async -> Bool {
        guard answer == nil, !Task.isCancelled else { return false }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                answer = continuation
                self.otherWay = otherWay
                self.waits = waits
                panel.anchor = { [weak window] in window }
                show(spec)
            }
        } onCancel: {
            MainDelivery().later { self.finish(false) } // after the card is up, whoever cancels
        }
    }

    private func show(_ spec: CmuxDialogSpec) {
        panel.show(spec) { [weak self] in self?.pressed($0) }
        panel.personOnlyClick?.shown()
    }

    /// Draws `error` on the card and says it to VoiceOver, once: a program's further presses draw no new card, so they
    /// never hold off the person's own click, which waits a moment after each one. The card's own line then changes in
    /// place (the time left), unless that would move its buttons.
    private func say(_ error: String) {
        guard let card = panel.dialogView, card.spec.error != error, !card.changeError(error) else { return }
        var spec = card.spec
        spec.error = error
        show(spec)
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: error, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    /// A press by click or key. The yes is not answered here: only `onPersonPress` takes it.
    private func pressed(_ id: String) {
        switch id {
        case Self.cancelID: finish(false)
        case Self.otherWayID:
            guard asking == nil, let otherWay else { return }
            if let why = waits?() { return say(why) }
            // task-owner: one Touch ID or password question; the card's end cancels it.
            asking = Task { [weak self] in
                let yes = await otherWay()
                guard !Task.isCancelled else { return }
                self?.asking = nil
                if yes { self?.finish(true) }
            }
        default: break
        }
    }

    private func finish(_ yes: Bool) {
        guard let answer else { return }
        self.answer = nil
        asking?.cancel()
        asking = nil
        otherWay = nil
        waits = nil
        panel.hide()
        answer.resume(returning: yes)
    }
}
