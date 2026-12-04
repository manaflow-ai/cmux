/// The wakes of the readers of one workspace id (``DaemonStore/workspace(id:)``, ``StoreIndex/workspaceIDWaits``).
extension StoreIndex {
    /// The record under workspace id `id` changed from `before`: wakes the id's readers, or holds the wake to the
    /// end of the lift.
    mutating func noteID(_ id: String, before: WorkspaceModel?) {
        guard heldIDs != nil else { return workspaceIDWaits.touch(id) }
        if heldIDs?.index(forKey: id) == nil { heldIDs?[id] = .some(before) }
    }

    /// Holds the id wakes while the overlay is lifted (`DaemonStore.holdOverlayPublication`): a lift and a restore
    /// that put the same record back under an id (a create's stand-in at each daemon batch) wake none of its readers.
    mutating func holdWorkspaceIDWaits() { heldIDs = heldIDs ?? [:] }

    /// Ends the hold: wakes the readers of each id whose record is not the one it had before the lift.
    mutating func publishWorkspaceIDWaits() {
        guard let held = heldIDs else { return }
        heldIDs = nil
        for (id, before) in held where workspacesByID[id] !== before { workspaceIDWaits.touch(id) }
    }
}
