import Foundation

extension DaemonStore {
    /// Applies the rows a `personal-changed` event carries (``PersonalDelta``) to the personal state the store
    /// holds. False when the store must refetch `list-personal` instead: no delta (an older daemon, a change too big
    /// to carry), another base, or a splice that does not fit. A refetch in flight does not stop it: its reply,
    /// if older than what the store then holds, is dropped when it lands (`refetchPersonal`).
    func applyPersonalDelta(_ delta: PersonalDelta?) -> Bool {
        guard let delta, let base = personalRefetch.base else { return false }
        // The store already holds this state or a newer one (a snapshot or a refetch read after the change).
        if delta.revision <= base.revision { return true }
        guard let next = delta.applied(to: base) else { return false }
        applyPersonal(next, rowsOnly: delta.rowsOnly)
        // This change is held now: a refetch owed for an earlier one is still owed, one for this one is not.
        personalRefetch.heldDelta(through: delta.revision)
        return true
    }
}
