/// The `sidebar_model` op of `cmux_layout_reducer_json` (cmux-layout-reducer sidebar_model.rs): Toggle Sidebar, the
/// selection's drawn order, the selection after a close and the machine options the list draws. ``SidebarModel``
/// keeps its observation, caches and localized text; Rust decides.
nonisolated enum RustSidebarModel {
    struct View: Codable {
        var presentation: String
        var style: String
        var railOpen: Bool
        var floating: Bool
    }

    struct Presented: Decodable {
        var view: View
        var changed: Bool
    }

    struct Machine: Encodable {
        var id: String
        var kind: String
        var holdsStatusLabel: Bool
        var attention: Bool
    }

    struct Machines: Decodable {
        var cloud: [String]
        var marked: [String]
        var statusLabels: [String]
    }

    struct AfterClose: Decodable {
        var selection: [String]
        var active: String?
        var moved: Bool
    }

    private struct Ordered: Decodable { var ordered: [String] }

    private struct Toggle: Encodable {
        let rule = "toggle"
        var view: View
    }

    private struct OrderedSelection: Encodable {
        let rule = "orderedSelection"
        var selection: [String]
        var listed: [String]
        var drawn: [String]
    }

    private struct DropClosed: Encodable {
        let rule = "dropClosed"
        var selection: [String]
        var active: String?
        var closed: [String]
        var successor: String?
    }

    private struct ListMachines: Encodable {
        let rule = "listMachines"
        var machines: [Machine]
        var groupsByComputer: Bool
        var showsLocalMachine: Bool
    }

    static func toggle(_ view: View) -> Presented? {
        RustSidebarClient.call("sidebar_model", Toggle(view: view), as: Presented.self)
    }

    static func orderedSelection(_ selection: Set<WorkspaceID>, listed: [WorkspaceID], drawn: [WorkspaceID]) -> [WorkspaceID]? {
        let request = OrderedSelection(selection: selection.map(\.rawValue), listed: listed.map(\.rawValue), drawn: drawn.map(\.rawValue))
        return RustSidebarClient.call("sidebar_model", request, as: Ordered.self)?.ordered.map(WorkspaceID.init)
    }

    static func dropClosed(selection: Set<WorkspaceID>, active: WorkspaceID?, closed: Set<WorkspaceID>,
                           successor: WorkspaceID?) -> AfterClose? {
        let request = DropClosed(selection: selection.map(\.rawValue), active: active?.rawValue, closed: closed.map(\.rawValue),
                                 successor: successor?.rawValue)
        return RustSidebarClient.call("sidebar_model", request, as: AfterClose.self)
    }

    static func listMachines(_ machines: [Machine], groupsByComputer: Bool, showsLocalMachine: Bool) -> Machines? {
        let request = ListMachines(machines: machines, groupsByComputer: groupsByComputer, showsLocalMachine: showsLocalMachine)
        return RustSidebarClient.call("sidebar_model", request, as: Machines.self)
    }
}
