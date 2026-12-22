import AppKit
import CmuxMetalListCore
import CmuxNextDesign
import Foundation

// An apply reads the model again (`SidebarMetalList.applied`): only the rows whose drawing reads something that changed
// lay out again, not every row the Metal list holds. A streamed row or a pin re-laid out every row on screen (each a
// template configured, displayed and compiled): main thread 12 ms per frame at p95 for 50 rows streaming, against 7 ms
// for today's views, which configure their rows and draw nothing more (the list bench on cmux23).
//
// A workspace row draws its workspace and its row (the row is in the Metal row's hash, so the engine lays out a changed
// one itself), whether it is among the selected or on-screen workspaces, and a few things that hold for the whole list.
// Everything else it shows (hover, selection, rename, the card's riders) reaches the Metal list as `rowsChanged` or
// `statesChanged`. A group header rolls up its members: its inputs are what it shows of them (`GroupHeaderRowView.Content`),
// so a member's tick that changes no header's mark lays out no header. The other rows lay out again on every apply.
/// What a row's drawing reads from the model besides its layout row (`SidebarMetalList.inputs(of:in:)`): the values,
/// so a change is told by equality, never by a hash alone.
enum SidebarMetalInputs: Hashable {
    case group(GroupHeaderRowView.Content)
    case workspace(SidebarWorkspace, WorkspaceRowContent?, selected: Bool, onScreen: Bool)
}

/// What every row's drawing reads from the whole list and the app (`SidebarMetalList.listInputs`), as values.
struct SidebarMetalListInputs: Hashable {
    var words: [String]
    var flags: [Bool]
    var titleSize: CGFloat
    var revisions: [UInt64]
}

extension SidebarMetalList {
    /// What `key`'s drawing reads from the model besides its layout row, as `SidebarListView.configure` reads it; nil
    /// for a row that is laid out again on every apply.
    func inputs(of key: SidebarRowKey, in list: SidebarListView) -> SidebarMetalInputs? {
        if case let .group(id) = key {
            // A header rolls up its members: what it shows of them is in its look, worked out as `configure` does.
            guard let row = list.displayed.row(for: key), let look = list.groupHeaderLook(id, row: row) else { return nil }
            return .group(look.content(row: row))
        }
        guard case let .workspace(id) = key, let workspace = list.workspaces[id] else { return nil }
        return .workspace(workspace, list.displayed.row(for: key)?.content, selected: list.model.selection.contains(id),
                          onScreen: list.model.onScreen.contains(id))
    }

    /// What every row's drawing reads from the whole list and the app (`SidebarListView.configure` and the row views):
    /// a change lays every row out again. The app-wide part is what the sidebar's observation reloads the list for
    /// (`SidebarView+Observation`) and a row view reads itself: the design settings, the section look, the session tree.
    func listInputs(_ list: SidebarListView) -> SidebarMetalListInputs {
        let design = DesignSettings.shared
        let tree = SidebarSessionTree.shared
        return SidebarMetalListInputs(
            words: [String(describing: list.model.rowBadgeStyle), String(describing: list.focusedGroup),
                    String(describing: design.attention), String(describing: design.calmMode),
                    String(describing: design.sidebarSections), String(describing: SidebarSectionTunables.currentLook)],
            flags: [SidebarTunables.multiViewOn, list.showsFocusRing, Motion.indicators.animatesLoops],
            titleSize: SidebarStyle.titleFont.pointSize,
            revisions: [tree.shapeRevision, tree.parentsRevision, tree.statesRevision, tree.pullRequestsRevision])
    }

    /// The held rows' marks a gesture paints with no apply (`configure`, `syncRowStates`): the hover pill, which a held
    /// drag turns off (1), the drop-target fill of a held drag's or a document's target (2), and the selection (4).
    /// `flush` lays out the rows whose marks changed, not every row: in the list inputs, each new drop target laid out
    /// every row on screen.
    func rowMarks(_ list: SidebarListView) -> [SidebarRowKey: UInt8] {
        var marks: [SidebarRowKey: UInt8] = [:]
        if let hovered = list.hoveredKey, list.drag == nil { marks[hovered] = 1 }
        if let selected = list.selectedRowKey { marks[selected, default: 0] |= 4 }
        guard list.drag != nil || list.external != nil else { return marks }
        let layout = list.displayed
        for row in layout.rows[held.rows.clamped(to: 0..<layout.rows.count)] {
            let target = switch row.key {
            case let .workspace(id):
                list.external?.proposal == .intoWorkspace(id) || list.drag?.target == .ontoWorkspace(id) || list.standsForDropGroup(row)
            case let .group(id): list.highlightsDropGroup(id)
            default: false
            }
            if target { marks[row.key, default: 0] |= 2 }
        }
        return marks
    }

    /// The rows an apply changed the drawing of: the workspace rows and group headers drawn since whose inputs changed,
    /// and every other held row. Nil when something the whole list reads changed: every row.
    func rereadRows(_ list: SidebarListView) -> Set<String>? {
        let whole = listInputs(list)
        guard whole == drawnListInputs else {
            drawnListInputs = whole
            drawnInputs.removeAll()
            return nil
        }
        var ids: Set<String> = []
        for (key, drawn) in drawnInputs where inputs(of: key, in: list) != drawn { ids.insert(SidebarMetalRow.id(key)) }
        let layout = list.displayed
        let held = self.held.rows.clamped(to: 0..<layout.rows.count)
        for row in layout.rows[held] where drawnInputs[row.key] == nil { ids.insert(SidebarMetalRow.id(row.key)) }
        return ids
    }

    /// The drawn rows' inputs, kept for the held rows only. A row whose inputs are let go loses its cached drawing too,
    /// so it lays out again when it is held again, whatever changed meanwhile.
    func keepDrawnInputs(for layout: SidebarLayout) {
        let held = self.held.rows.clamped(to: 0..<layout.rows.count)
        guard drawnInputs.count > held.count * 2 + 64 else { return }
        let keys = Set(layout.rows[held].map(\.key))
        let gone = drawnInputs.keys.filter { !keys.contains($0) }
        for key in gone { drawnInputs[key] = nil }
        view.engine.invalidateRows(gone.map(SidebarMetalRow.id))
    }
}
