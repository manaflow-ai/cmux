import Foundation

// Keyboard reorder (Cmd-Opt-Up/Down, Move Up/Down): one slot at a time, as one block.
extension SidebarModel {
    /// Cmd-Opt-Up/Down: move the selection one slot. Returns false at a
    /// boundary or while filtering.
    @discardableResult
    public func moveSelection(_ direction: KeyboardReorder.Direction) -> Bool {
        move(orderedSelection, direction)
    }

    /// Move Up/Down on row `id`: moves ``actionTargets(for:)`` one slot as one block, as
    /// Cmd-Opt-Up/Down does. Returns false at a boundary or while reordering is locked.
    @discardableResult
    public func moveActionTargets(of id: WorkspaceID, _ direction: KeyboardReorder.Direction) -> Bool {
        move(actionTargets(for: id), direction)
    }

    private func move(_ ids: [WorkspaceID], _ direction: KeyboardReorder.Direction) -> Bool {
        guard !locksReorder, !ids.isEmpty else { return false }
        if isFiltering, let docDrag {
            guard docDrag.keyboardMove(ids, up: direction == .up, model: self) else { return false }
            noteUserMove()
            return true
        }
        guard let position = KeyboardReorder.target(moving: ids, direction: direction, in: sections) else { return false }
        noteUserMove()
        send(.reorder(ids, to: position))
        return true
    }
}
