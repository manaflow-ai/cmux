public import AppKit
import CmuxNextActions

/// The Create a Space page's computer menu: This Mac, every known or discovered remote host,
/// then Add Remote Host…. Mirrors ``SpaceComposerProfileMenu`` so every row runs through the
/// menu's own `ActionRegistry` with no custom Obj-C selector (`check-menu-actions.py`).
@MainActor
public final class SpaceComposerComputerMenu: NSObject {
    public struct Host: Equatable, Sendable {
        public let destination: String
        public let title: String
        public let isCurrent: Bool

        public init(destination: String, title: String, isCurrent: Bool) {
            self.destination = destination
            self.title = title
            self.isCurrent = isCurrent
        }
    }

    public static var remoteHostTitle: String { Strings.spaceComposerRemoteHostLabel }

    static let localActionID = ActionID(rawValue: "spaceComposer.computer.local")
    static let addRemoteActionID = ActionID(rawValue: "spaceComposer.computer.addRemote")

    private let pickLocal: () -> Void
    private let pickHost: (String) -> Void
    private let addRemote: () -> Void
    /// A cmux Cloud environment was picked (its id; ``addCloud(_:to:registry:)``).
    public var pickCloud: (String) -> Void = { _ in }
    /// The cmux Cloud submenu's Sign In was picked.
    public var signInCloud: () -> Void = {}
    /// The last built menu's rows. Its rows' target holds it weakly; the menu object keeps it.
    private(set) var registry = ActionRegistry()

    public init(pickLocal: @escaping () -> Void, pickHost: @escaping (String) -> Void, addRemote: @escaping () -> Void) {
        self.pickLocal = pickLocal
        self.pickHost = pickHost
        self.addRemote = addRemote
    }

    static func hostActionID(of destination: String) -> ActionID {
        ActionID(rawValue: "spaceComposer.computer.host.\(destination)")
    }

    public func menu(isLocal: Bool, hosts: [Host], isAddingRemote: Bool, cloud: Cloud? = nil) -> NSMenu {
        let registry = ActionRegistry()
        self.registry = registry
        let menu = NSMenu()
        registry.register(Action(id: Self.localActionID, title: Strings.spaceComposerThisMac) { [pickLocal] in pickLocal() })
        if let local = registry.makeMenuItem(for: Self.localActionID) {
            local.state = isLocal ? .on : .off
            menu.addItem(local)
        }
        if !hosts.isEmpty {
            menu.addItem(.separator())
            for host in hosts {
                let destination = host.destination
                let actionID = Self.hostActionID(of: destination)
                registry.register(Action(id: actionID, title: host.title) { [pickHost] in pickHost(destination) })
                guard let item = registry.makeMenuItem(for: actionID) else { continue }
                item.state = host.isCurrent ? .on : .off
                menu.addItem(item)
            }
        }
        if let cloud {
            menu.addItem(.separator())
            addCloud(cloud, to: menu, registry: registry)
        }
        menu.addItem(.separator())
        registry.register(Action(id: Self.addRemoteActionID, title: Strings.spaceComposerAddRemoteHost) { [addRemote] in addRemote() })
        if let add = registry.makeMenuItem(for: Self.addRemoteActionID) {
            add.state = isAddingRemote ? .on : .off
            menu.addItem(add)
        }
        return menu
    }
}
