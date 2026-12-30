import CmuxNextFilePages

extension InternalPageID {
    /// The markdown page (diff-host S6), a pane tab.
    nonisolated static let markdown = InternalPageID(rawValue: "markdown")
    /// The code editor page (diff-host S7), a pane tab.
    nonisolated static let editor = InternalPageID(rawValue: "editor")
}

extension FilePageKind {
    nonisolated var page: InternalPageID { self == .markdown ? .markdown : .editor }
}
