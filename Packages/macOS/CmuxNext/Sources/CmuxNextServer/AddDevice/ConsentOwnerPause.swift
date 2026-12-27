extension JoinConsentModel {
    /// The sheet's other way (``CmuxDialogButton/ownerWay(after:)``), which any press may start: Allow after the
    /// device owner's own check, not again at once after a cancelled one.
    func answerByOwner() async {
        guard ask != nil, !writing else { return }
        guard !ownerPause.waits else { return allowRefused(why: "a question soon after a cancelled one", saying: JoinConsentStrings.confirmWaits) }
        ownerPause.ended(cancelled: await answer(allow: true) == JoinConsentStrings.confirmCancelled)
    }
}

extension ReadGrantAskModel {
    /// The card's other way, which any press may start (``JoinConsentModel/answerByOwner()``).
    func answerByOwner() async {
        guard ask != nil, !writing else { return }
        guard !ownerPause.waits else { return allowRefused(why: "a question soon after a cancelled one", saying: JoinConsentStrings.confirmWaits) }
        ownerPause.ended(cancelled: await answer(allow: true) == ReadGrantAskStrings.confirmCancelled)
    }
}
