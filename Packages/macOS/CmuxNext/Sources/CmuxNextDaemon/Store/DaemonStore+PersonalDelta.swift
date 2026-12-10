import Foundation

extension DaemonStore {
    /// Applies the rows a `personal-changed` event carries (``PersonalDelta``) to the personal state the store
    /// holds. False when the store must refetch `list-personal` instead: no delta (an older daemon, a change too big
    /// to carry), another base, a splice that does not fit, or a refetch still owed.
    func applyPersonalDelta(_ delta: PersonalDelta?) -> Bool {
        guard let delta, personalRefetch.settled, let base = personalRefetch.base else { return false }
        // The store already holds this state or a newer one (a snapshot read after the change).
        if delta.revision <= base.revision { return true }
        guard let next = delta.applied(to: base) else { return false }
        applyPersonal(next)
        return true
    }
}
