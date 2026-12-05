import CmuxNextDesign
import Foundation

/// The `sidebar_model` op of `cmux_layout_reducer_json` (cmux-layout-reducer sidebar_model.rs): Toggle Sidebar's next
/// state, the selection in drawn order, the selection after a close, and the machine marks and status labels the list
/// draws, plus the selection gestures (click, Cmd-click, Shift-click, arrow keys), a row verb's targets, the sections a
/// reveal opens, whether a selection change re-projects, and whether loose row edits splice (sidebar_model_selection.rs).
/// `SidebarModel` keeps its observation, caches and callbacks and the localized text; Rust decides.
nonisolated enum RustSidebarModel {
    struct View: Codable, Equatable {
        var presentation: String
        var style: String
        var railOpen: Bool
        var floating: Bool
    }

    struct Presented: Decodable { var view: View; var changed: Bool }

    struct AfterClose: Decodable {
        var selection: [String]
        var active: String?
        var moved: Bool
    }

    struct Machine: Encodable {
        var id: String
        var kind: String
        var holdsStatusLabel: Bool
        var attention: Bool
    }

    /// What `listMachines` reads of the listed machines, the key of the model's reply cache: no localized label is read
    /// for a list whose machines' kinds and statuses did not change.
    struct MachinesRequest: Hashable, Sendable {
        struct Listed: Hashable, Sendable { var id: String, kind: String, holdsStatusLabel: Bool, status: SidebarMachine.Status }
        var machines: [Listed], groupsByComputer: Bool, showsLocalMachine: Bool

        init(_ listed: [SidebarMachine], groupsByComputer: Bool, showsLocalMachine: Bool) {
            machines = listed.map { Listed(id: $0.id.rawValue, kind: $0.kind.rawValue, holdsStatusLabel: $0.holdsStatusLabel, status: $0.status) }
            (self.groupsByComputer, self.showsLocalMachine) = (groupsByComputer, showsLocalMachine)
        }
    }

    struct Machines: Decodable, Sendable {
        var cloud: [String]
        var markedAt: [Int]
        var statusLabelsAt: [Int]
    }

    private struct Toggle: Encodable { let rule = "toggle"; var view: View }
    private struct OrderedSelection: Encodable { let rule = "orderedSelection"; var selection: [String]; var listed: [String]; var drawn: [String] }
    private struct Ordered: Decodable { var ordered: [String] }
    private struct DropClosed: Encodable { let rule = "dropClosed"; var selection: [String]; var active: String?; var closed: [String]; var successor: String? }
    private struct ListMachines: Encodable { let rule = "listMachines"; var machines: [Machine]; var groupsByComputer: Bool; var showsLocalMachine: Bool }

    /// The selection state a gesture reads (`SelectionState`, sidebar_model_selection.rs). `pending`: the rows the
    /// gesture reads that are still being made (placeholders), never selected or stepped onto.
    struct SelectionState: Encodable {
        var selection: [String]
        var anchor: String?
        var extent: String?
        var shown: String?
        var pending: [String]
    }

    /// A gesture's answer: the state after it, the active workspace to set first, and the `.select` it sends (with
    /// `preserve`, the answered selection is put back over the intent's singular echo).
    struct Selected: Decodable {
        var selection: [String]
        var anchor: String?
        var extent: String?
        var setActive: String?
        var select: String?
        var preserve: Bool
    }

    /// One place a workspace is listed, as a reveal reads it (`Listing`).
    struct Listing: Encodable {
        var section: String
        var sectionCollapsed: Bool
        var layoutSection: String?
        var layoutCollapsed: Bool
    }

    struct Opened: Decodable {
        var sections: [String]
        var layoutSections: [String]
    }

    /// One node a loose edit takes out or adds: its workspace when a loose workspace row, and how many places the
    /// stored list lists that workspace.
    struct EditNode: Encodable { var workspace: String?; var listed: Int }
    struct SectionEdit: Encodable { var removed: [EditNode]; var inserted: [EditNode] }

    private struct Click: Encodable { let rule = "click"; var state: SelectionState; var id: String }
    private struct ToggleSelection: Encodable {
        let rule = "toggleSelection"; var state: SelectionState; var id: String; var listed: [String]; var drawn: [String]
    }
    private struct ExtendSelection: Encodable {
        let rule = "extendSelection"; var state: SelectionState; var id: String; var visibleOrder: [String]; var adding: Bool
    }
    private struct MoveActive: Encodable {
        let rule = "moveActive"; var state: SelectionState; var delta: Int; var extending: Bool; var visibleOrder: [String]
    }
    private struct ActionTargets: Encodable {
        let rule = "actionTargets"; var selection: [String]; var id: String; var listed: [String]; var drawn: [String]
    }
    private struct Targets: Decodable { var targets: [String] }
    private struct ExpandSections: Encodable { let rule = "expandSections"; var listings: [Listing] }
    private struct SelectionReprojects: Encodable {
        let rule = "selectionReprojects"; var spared: Bool; var workspace: String?; var hiddenByRule: Bool
        var hidesSections: Bool; var listed: Bool
    }
    private struct Reprojects: Decodable { var reprojects: Bool }
    private struct LooseEdits: Encodable { let rule = "looseEdits"; var edits: [SectionEdit] }
    private struct Splices: Decodable { var splices: Bool }

    /// A gesture's answer; nil when it changes nothing (a row still being made, the only selected row, a clamped
    /// Shift step) or the reducer refuses it.
    private static func gesture<Request: Encodable>(_ request: Request) -> Selected? {
        call(request, as: Selected?.self) ?? nil
    }

    static func click(_ state: SelectionState, id: WorkspaceID) -> Selected? {
        gesture(Click(state: state, id: id.rawValue))
    }

    static func toggleSelection(_ state: SelectionState, id: WorkspaceID, listed: [WorkspaceID], drawn: [WorkspaceID]) -> Selected? {
        gesture(ToggleSelection(state: state, id: id.rawValue, listed: listed.map(\.rawValue), drawn: drawn.map(\.rawValue)))
    }

    static func extendSelection(_ state: SelectionState, to id: WorkspaceID, visibleOrder: [WorkspaceID], adding: Bool) -> Selected? {
        gesture(ExtendSelection(state: state, id: id.rawValue, visibleOrder: visibleOrder.map(\.rawValue), adding: adding))
    }

    static func moveActive(_ state: SelectionState, by delta: Int, extending: Bool, visibleOrder: [WorkspaceID]) -> Selected? {
        gesture(MoveActive(state: state, delta: delta, extending: extending, visibleOrder: visibleOrder.map(\.rawValue)))
    }

    static func actionTargets(_ selection: Set<WorkspaceID>, id: WorkspaceID, listed: [WorkspaceID], drawn: [WorkspaceID])
        -> [WorkspaceID]? {
        call(ActionTargets(selection: selection.map(\.rawValue), id: id.rawValue, listed: listed.map(\.rawValue),
                           drawn: drawn.map(\.rawValue)), as: Targets.self)?.targets.map { WorkspaceID($0) }
    }

    static func expandSections(_ listings: [Listing]) -> Opened? {
        call(ExpandSections(listings: listings), as: Opened.self)
    }

    static func selectionReprojects(spared: Bool, workspace: WorkspaceID?, hiddenByRule: Bool, hidesSections: Bool, listed: Bool)
        -> Bool? {
        call(SelectionReprojects(spared: spared, workspace: workspace?.rawValue, hiddenByRule: hiddenByRule,
                                 hidesSections: hidesSections, listed: listed), as: Reprojects.self)?.reprojects
    }

    static func splicesLooseEdits(_ edits: [SectionEdit]) -> Bool? {
        call(LooseEdits(edits: edits), as: Splices.self)?.splices
    }

    private static func call<Request: Encodable, Response: Decodable>(_ request: Request, as: Response.Type) -> Response? {
        RustSidebarClient.call("sidebar_model", request, as: Response.self)
    }

    static func toggle(presentation: SidebarPresentation, style: SidebarLayoutStyle, railOpen: Bool, floating: Bool) -> Presented? {
        let view = View(presentation: presentation == .hidden ? "hidden" : "shown", style: style == .rail ? "rail" : "standard",
                        railOpen: railOpen, floating: floating)
        return call(Toggle(view: view), as: Presented.self)
    }

    static func orderedSelection(_ selection: Set<WorkspaceID>, listed: [WorkspaceID], drawn: [WorkspaceID]) -> [WorkspaceID]? {
        call(OrderedSelection(selection: selection.map(\.rawValue), listed: listed.map(\.rawValue), drawn: drawn.map(\.rawValue)),
             as: Ordered.self)?.ordered.map { WorkspaceID($0) }
    }

    static func dropClosed(_ selection: Set<WorkspaceID>, active: WorkspaceID?, closed: Set<WorkspaceID>, successor: WorkspaceID?)
        -> (selection: Set<WorkspaceID>, active: WorkspaceID?, moved: Bool)? {
        guard let reply = call(DropClosed(selection: selection.map(\.rawValue), active: active?.rawValue,
                                          closed: closed.map(\.rawValue), successor: successor?.rawValue), as: AfterClose.self)
        else { return nil }
        return (Set(reply.selection.map { WorkspaceID($0) }), reply.active.map { WorkspaceID($0) }, reply.moved)
    }

    /// `listMachines`, answered from `cache` while the machines' kinds and statuses stay the same: no JSON call and no
    /// localized label read per relayout. `attention`: whether `Strings.attentionStatus` has a label for a status.
    static func listMachines(_ listed: [SidebarMachine], cache: RustReplyCache<MachinesRequest, Machines>,
                             attention: (SidebarMachine.Status) -> Bool, groupsByComputer: Bool, showsLocalMachine: Bool) -> Machines? {
        let request = MachinesRequest(listed, groupsByComputer: groupsByComputer, showsLocalMachine: showsLocalMachine)
        return cache.reply(request) {
            listMachines(listed, attention: listed.map { attention($0.status) }, groupsByComputer: groupsByComputer,
                         showsLocalMachine: showsLocalMachine)
        }
    }

    /// `attention`: per listed machine, whether `Strings.attentionStatus` has a label for it (read on the main actor).
    static func listMachines(_ listed: [SidebarMachine], attention: [Bool], groupsByComputer: Bool, showsLocalMachine: Bool)
        -> Machines? {
        let machines = zip(listed, attention).map { machine, attention in
            Machine(id: machine.id.rawValue, kind: machine.kind.rawValue, holdsStatusLabel: machine.holdsStatusLabel,
                    attention: attention)
        }
        return call(ListMachines(machines: machines, groupsByComputer: groupsByComputer, showsLocalMachine: showsLocalMachine),
                    as: Machines.self)
    }
}
