public import AppKit
public import CmuxNextActions

extension JoinedMachine {
    /// A joined machine's "…" menu: the registry's rows for it, run on its id with the row it opened
    /// on (`rowID`, where Check records its result).
    @MainActor public func menu(rowID: String, registry: ActionRegistry) -> NSMenu {
        let menu = registry.makeContextMenu(for: .joinedMachine, target: ActionTargetRef(kind: .machine, id: id),
                                            arguments: ["row": .string(rowID)])
        // A Mac opens here, with its own workspaces; Open and Reconnect are one action.
        guard isMac, state != .revoked,
              let open = registry.makeContextMenuItem(for: "machine.reconnect", in: .joinedMachine,
                                                      target: ActionTargetRef(kind: .machine, id: JoinedMachine.healthID(id)), title: openTitle) else { return menu }
        open.isEnabled = opensOverHub
        menu.insertItem(open, at: 0)
        if menu.items.count > 1 { menu.insertItem(.separator(), at: 1) }
        return menu
    }

    /// "Open <name>".
    public nonisolated var openTitle: String { AddMachineStrings.open(name) }

    /// Why groups and order of the Mac `name` do not change here.
    public nonisolated static func arrangedThere(_ name: String) -> String { AddMachineStrings.arrangedThere(name) }
}

extension JoinedMachineAction {
    /// The registered action of a joined machine's menu row (`JoinedMachineActionCatalog`).
    public var actionID: ActionID { ActionID(rawValue: "machine.joined.\(rawValue)") }
}
