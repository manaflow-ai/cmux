public import CmuxNextDaemon

/// What a Todo page row may do, as closures: rows hold no model (the snapshot-boundary rule).
public struct WorkspaceTodoRowActions {
    public var toggle: @MainActor (String) -> Void
    public var setState: @MainActor (String, WorkspaceChecklistItem.State) -> Void
    public var startEditing: @MainActor (String) -> Void
    public var commitEdit: @MainActor (String, String) -> Void
    public var cancelEdit: @MainActor () -> Void
    public var attachImages: @MainActor (String) -> Void
    public var remove: @MainActor (String) -> Void

    public init(toggle: @escaping @MainActor (String) -> Void,
                setState: @escaping @MainActor (String, WorkspaceChecklistItem.State) -> Void,
                startEditing: @escaping @MainActor (String) -> Void,
                commitEdit: @escaping @MainActor (String, String) -> Void,
                cancelEdit: @escaping @MainActor () -> Void,
                attachImages: @escaping @MainActor (String) -> Void,
                remove: @escaping @MainActor (String) -> Void) {
        (self.toggle, self.setState, self.startEditing, self.commitEdit) = (toggle, setState, startEditing, commitEdit)
        (self.cancelEdit, self.attachImages, self.remove) = (cancelEdit, attachImages, remove)
    }
}
