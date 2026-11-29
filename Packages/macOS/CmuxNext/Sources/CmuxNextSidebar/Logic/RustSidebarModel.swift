import CmuxNextDesignTokens
import Foundation

/// The `sidebar_model` op of `cmux_layout_reducer_json` (cmux-layout-reducer sidebar_model.rs): Toggle Sidebar's next
/// state, the selection in drawn order, the selection after a close, and the machine marks and status labels the list
/// draws. `SidebarModel` keeps its observation, caches and callbacks and the localized text; Rust decides.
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

    struct Machines: Decodable {
        var cloud: [String]
        var markedAt: [Int]
        var statusLabelsAt: [Int]
    }

    private struct Toggle: Encodable { let rule = "toggle"; var view: View }
    private struct OrderedSelection: Encodable { let rule = "orderedSelection"; var selection: [String]; var listed: [String]; var drawn: [String] }
    private struct Ordered: Decodable { var ordered: [String] }
    private struct DropClosed: Encodable { let rule = "dropClosed"; var selection: [String]; var active: String?; var closed: [String]; var successor: String? }
    private struct ListMachines: Encodable { let rule = "listMachines"; var machines: [Machine]; var groupsByComputer: Bool; var showsLocalMachine: Bool }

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

    static func listMachines(_ listed: [SidebarMachine], groupsByComputer: Bool, showsLocalMachine: Bool) -> Machines? {
        let machines = listed.map {
            Machine(id: $0.id.rawValue, kind: $0.kind.rawValue, holdsStatusLabel: $0.holdsStatusLabel,
                    attention: Strings.attentionStatus($0.status) != nil)
        }
        return call(ListMachines(machines: machines, groupsByComputer: groupsByComputer, showsLocalMachine: showsLocalMachine),
                    as: Machines.self)
    }
}
