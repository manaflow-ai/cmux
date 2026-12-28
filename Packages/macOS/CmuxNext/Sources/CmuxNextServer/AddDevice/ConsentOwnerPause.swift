extension JoinConsentModel {
    /// The sheet's other way (``CmuxDialogButton/ownerWay(after:)``), which any press may start: Allow after the
    /// device owner's own check, not again at once after a cancelled one.
    func answerByOwner() async {
        guard ask != nil, !writing else { return }
        if let left = ownerPause.left { return allowRefused(why: "a question soon after a cancelled one", saying: JoinConsentStrings.confirmWaits(left)) }
        let error = await answer(allow: true)
        ownerPause.ended(error == nil ? .yes : error == JoinConsentStrings.confirmCancelled ? .cancelled : .failed)
    }
}

extension ReadGrantAskModel {
    /// The card's other way, which any press may start (``JoinConsentModel/answerByOwner()``).
    func answerByOwner() async {
        guard ask != nil, !writing else { return }
        if let left = ownerPause.left { return allowRefused(why: "a question soon after a cancelled one", saying: JoinConsentStrings.confirmWaits(left)) }
        let error = await answer(allow: true)
        ownerPause.ended(error == nil ? .yes : error == ReadGrantAskStrings.confirmCancelled ? .cancelled : .failed)
    }
}
