public import AppKit
public import CmuxNextActions
import CmuxNextDesign

extension JoinedMachine {
    /// A joined machine's "…" menu: the registry's rows for it, run on its id with the row it opened
    /// on (`rowID`, where Check records its result).
    @MainActor public func menu(rowID: String, registry: ActionRegistry) -> NSMenu {
        let menu = registry.makeContextMenu(for: .joinedMachine, target: ActionTargetRef(kind: .machine, id: id),
                                            arguments: ["row": .string(rowID)])
        // A Mac opens here, with its own workspaces; Open and Reconnect are one action.
        guard opensAsMac,
              let open = registry.makeContextMenuItem(for: "machine.reconnect", in: .joinedMachine,
                                                      target: ActionTargetRef(kind: .machine, id: JoinedMachine.healthID(id)), title: openTitle) else { return menu }
        open.isEnabled = opensOverHub
        menu.insertItem(open, at: 0)
        if menu.items.count > 1 { menu.insertItem(.separator(), at: 1) }
        return menu
    }

    /// Whether it opens here with its own workspaces: a Mac whose credential stands.
    public nonisolated var opensAsMac: Bool { isMac && state != .revoked }

    /// Asks the person here whether a program may open this Mac: true only on their own click. Opening it can put a
    /// question on that Mac's screen, so a program never starts it alone.
    @MainActor public func askToOpen() async -> Bool {
        await CmuxDialogCenter.shared.askConsent(title: openTitle, lines: [AddMachineStrings.programAsks(name)], allow: openTitle,
                                                 deny: AddMachineStrings.cancel, identifier: "cmux.dialog.openMac")
    }

    /// Why a page of the Mac `name` is blank here, and its button.
    public nonisolated static func pageWaits(_ name: String) -> String { AddMachineStrings.pageWaits(name) }
    public nonisolated static var loadPage: String { AddMachineStrings.loadPage }

    /// Why a chat or terminal of the Mac `name` waits here, and its button (``MachineWaitsView``).
    public nonisolated static func chatWaits(_ name: String) -> String { AddMachineStrings.chatWaits(name) }
    public nonisolated static var chatAsleep: String { AddMachineStrings.chatAsleep }
    public nonisolated static var chatFolderProtected: String { AddMachineStrings.chatFolderProtected }
    public nonisolated static var chatStateUnknown: String { AddMachineStrings.chatStateUnknown }
    public nonisolated static var showChat: String { AddMachineStrings.showChat }
    public nonisolated static func terminalWaits(_ name: String) -> String { AddMachineStrings.terminalWaits(name) }
    public nonisolated static var savedScreenNeedsUpdate: String { AddMachineStrings.savedScreenNeedsUpdate }
    public nonisolated static var restartTerminal: String { AddMachineStrings.restartTerminal }

    /// "Open <name>".
    public nonisolated var openTitle: String { AddMachineStrings.open(name) }

    /// Why groups and order of the Mac `name` do not change here.
    public nonisolated static func arrangedThere(_ name: String) -> String { AddMachineStrings.arrangedThere(name) }
}

extension JoinedMachineAction {
    /// The registered action of a joined machine's menu row (`JoinedMachineActionCatalog`).
    public var actionID: ActionID { ActionID(rawValue: "machine.joined.\(rawValue)") }
}
