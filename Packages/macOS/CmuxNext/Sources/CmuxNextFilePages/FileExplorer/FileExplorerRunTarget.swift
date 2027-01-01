public import Foundation

/// The tree an explorer action runs on, and what the run needs from its window.
public struct FileExplorerRunTarget {
    public let model: FileExplorerModel
    /// The window's undo stack (Move to Trash puts its Put Back there).
    public var undoManager: UndoManager?
    /// Edits an item's name in its row (Rename, and a new item's first name).
    public var rename: @MainActor (URL) -> Void

    public init(model: FileExplorerModel, undoManager: UndoManager? = nil, rename: @escaping @MainActor (URL) -> Void = { _ in }) {
        self.model = model
        self.undoManager = undoManager
        self.rename = rename
    }
}
