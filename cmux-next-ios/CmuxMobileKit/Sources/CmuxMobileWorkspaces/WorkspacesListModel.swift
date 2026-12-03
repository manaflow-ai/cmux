#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

/// One item of the Workspaces list, as plain values: a row's whole input, so
/// the list reconfigures exactly the items whose value changed.
enum WorkspacesListItem: Equatable {
    /// "Needs You", "Pinned", "Workspaces" / "Recent": a title that scrolls with the rows.
    case title(String)
    /// Every Mac is asleep (All Macs, no search).
    case asleep
    /// A Mac workspace group's header.
    case group(WorkspaceGroupHeaderModel)
    /// Group by Folder: a folder's header over its loose rows.
    case folder(WorkspaceFolderHeaderModel)
    /// One Mac's folded line (offline, not linked, or failed).
    case fold(WorkspaceFoldLineModel)
    case row(WorkspaceRowModel)
    /// Placeholder rows under the Mac lines while a Mac links.
    case loading

    var isRow: Bool {
        if case .row = self { return true }
        return false
    }
}

struct WorkspaceGroupHeaderModel: Hashable, Codable, Sendable {
    var group: MacWorkspaceGroup
    var macID: String
    var count: Int
    var canEdit: Bool
}

struct WorkspaceFolderHeaderModel: Hashable, Codable, Sendable {
    var folder: String
    var count: Int
}

struct WorkspaceFoldLineModel: Equatable {
    var fold: WorkspaceInbox.Fold
    var isOpen: Bool
    /// Filtered to this Mac: its rows alone, no line.
    var showsLine: Bool
    var typeSize: DynamicTypeSize
    var canReconnect: Bool
    var sameNames: MacNameDisambiguation
}

/// A view that reads the minute clock in its own body, so a tick redraws it and not the list
/// that holds it (a Mac line's "Last seen 4m ago").
struct OnMinute<Content: View>: View {
    let content: (Date) -> Content
    var body: some View { content(MinuteClock.shared.now) }
}

/// The Workspaces list's sections and items, as the collection shows them.
struct WorkspacesListModel: Equatable {
    var sections: [ListSectionIDs] = []
    var items: [String: WorkspacesListItem] = [:]
    /// Which model this is (the inbox memo's build), and, for a model updated from another one
    /// with the same sections, that model's version and the items it changed: the list applies
    /// those items alone instead of comparing every section and item.
    var version = 0
    var patchedFrom: Int?
    var patchedItems: Set<String> = []
    /// Of a patched model: the items that moved within their section (the rest kept their order).
    var patchedMoves: Set<String> = []

    static func == (a: Self, b: Self) -> Bool { a.sections == b.sections && a.items == b.items }

    static func rowID(_ workspaceID: String) -> String { "ws.\(workspaceID)" }
}
#endif
