import CmuxNextDesign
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

    /// What `listMachines` reads of the listed machines, the key of the model's reply cache: no localized label is read
    /// for a list whose machines' kinds and statuses did not change.
    struct MachinesRequest: Hashable, Sendable {
        struct Listed: Hashable, Sendable { var id: String, kind: String, holdsStatusLabel: Bool, status: SidebarMachine.Status }
        var machines: [Listed], groupsByComputer: Bool, showsLocalMachine: Bool, defaultMachine: String?

        init(_ listed: [SidebarMachine], groupsByComputer: Bool, showsLocalMachine: Bool, defaultMachine: MachineID?) {
            machines = listed.map { Listed(id: $0.id.rawValue, kind: $0.kind.rawValue, holdsStatusLabel: $0.holdsStatusLabel, status: $0.status) }
            (self.groupsByComputer, self.showsLocalMachine, self.defaultMachine) = (groupsByComputer, showsLocalMachine, defaultMachine?.rawValue)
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
    /// `defaultMachine`: the active Space's computer when it is not this Mac; its rows carry no mark and every other computer's do
    /// (remote-spaces-DESIGN.md S19). A library without the field ignores it and marks as before.
    private struct ListMachines: Encodable { let rule = "listMachines"; var machines: [Machine]; var groupsByComputer: Bool; var showsLocalMachine: Bool; var defaultMachine: String? }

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
                             attention: (SidebarMachine.Status) -> Bool, groupsByComputer: Bool, showsLocalMachine: Bool,
                             defaultMachine: MachineID? = nil) -> Machines? {
        let request = MachinesRequest(listed, groupsByComputer: groupsByComputer, showsLocalMachine: showsLocalMachine, defaultMachine: defaultMachine)
        return cache.reply(request) {
            listMachines(listed, attention: listed.map { attention($0.status) }, groupsByComputer: groupsByComputer,
                         showsLocalMachine: showsLocalMachine, defaultMachine: defaultMachine)
        }
    }

    /// `attention`: per listed machine, whether `Strings.attentionStatus` has a label for it (read on the main actor).
    static func listMachines(_ listed: [SidebarMachine], attention: [Bool], groupsByComputer: Bool, showsLocalMachine: Bool,
                             defaultMachine: MachineID? = nil) -> Machines? {
        let machines = zip(listed, attention).map { machine, attention in
            Machine(id: machine.id.rawValue, kind: machine.kind.rawValue, holdsStatusLabel: machine.holdsStatusLabel,
                    attention: attention)
        }
        return call(ListMachines(machines: machines, groupsByComputer: groupsByComputer, showsLocalMachine: showsLocalMachine,
                                 defaultMachine: defaultMachine?.rawValue), as: Machines.self)
    }
}
