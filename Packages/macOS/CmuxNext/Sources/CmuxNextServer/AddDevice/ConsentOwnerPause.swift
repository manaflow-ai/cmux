import CmuxNextSettings

extension JoinConsentModel {
    /// The sheet's other way (``CmuxDialogButton/ownerWay(after:)``), which any press may start: Allow after the
    /// device owner's own check, not again at once after a cancelled one.
    func answerByOwner() async {
        guard ask != nil, !writing else { return }
        if let left = ownerPause.left { return allowRefused(why: "a question soon after a cancelled one", saying: JoinConsentStrings.confirmWaits(left)) }
        ownerNo = nil
        let error = await answer(allow: true)
        ownerPause.ended(error == nil ? .yes : ownerNo.no)
    }
}

extension ReadGrantAskModel {
    /// The card's other way, which any press may start (``JoinConsentModel/answerByOwner()``).
    func answerByOwner() async {
        guard ask != nil, !writing else { return }
        if let left = ownerPause.left { return allowRefused(why: "a question soon after a cancelled one", saying: JoinConsentStrings.confirmWaits(left)) }
        ownerNo = nil
        let error = await answer(allow: true)
        ownerPause.ended(error == nil ? .yes : ownerNo.no)
    }
}

private extension JoinConsentConfirm? {
    /// The end of a question that allowed nothing.
    var no: OwnerAnswer {
        switch self {
        case .cancelled: .cancelled
        case .takenAway: .takenAway
        case .confirmed, .failed, .unavailable, nil: .failed
        }
    }
}
