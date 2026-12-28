import Foundation
import os

/// The sheet's own answers.
extension JoinConsentModel {
    /// The sheet's Deny or Allow. Allow writes through the same person path as the switch; when it does
    /// not take, the sheet stays up with the reason. While a write is in flight both buttons are disabled
    /// and a press does nothing, so a Deny never closes the sheet over a grant still landing. Not now on a
    /// `signedInMachines` ask writes the answer (off), so acpmux asks no more, and closes the sheet once it is kept;
    /// not kept, the sheet says so, and a second one that fails too puts it away (``putAway(at:)``).
    @discardableResult
    public func answer(allow: Bool) async -> String? {
        guard let refusal = ask, !writing else { return nil }
        guard allow, offers(refusal.surface) else {
            guard refusal.surface == .signedInMachines else {
                dismissAsk()
                return nil
            }
            guard let error = await set(.signedInMachines, on: false, answering: refusal) else { return nil }
            guard ask == refusal else { return error }
            guard askError != JoinConsentStrings.notNowNotSaved else {
                putAway()
                return error
            }
            askError = JoinConsentStrings.notNowNotSaved
            present(true)
            return error
        }
        if let error = await set(refusal.surface, on: true) {
            guard ask == refusal else { return error }
            askError = error
            present(true)
            return error
        }
        // The grant closed it already (``set(_:on:)``).
        if ask != nil { dismissAsk() }
        return nil
    }

    /// The sheet's Allow refused an input that is not the person's own click (``JoinConsentAskPanel``):
    /// the gate stays shut, and the sheet says so instead of doing nothing. `why` goes to the log.
    public func allowRefused(why: String) {
        guard ask != nil else { return }
        Self.logger.error("join consent: the sheet's Allow refused \(why, privacy: .public)")
        askError = JoinConsentStrings.personOnly
        present(true)
    }
}
