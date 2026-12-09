public import AppKit
import CmuxNextActions

/// The Computer menu's cmux Cloud entry (plans/cmux-next/remote-spaces-DESIGN.md S20): a submenu of the team's Cloud
/// environments (repository and image). A Space set to one gets a new machine from it for each new workspace. Every
/// row is an action of the menu's own registry, as the other rows are.
extension SpaceComposerComputerMenu {
    /// One Cloud environment the submenu offers.
    public struct CloudEnvironment: Equatable, Sendable {
        public let id: String
        public let name: String

        public init(id: String, name: String) {
            self.id = id
            self.name = name
        }
    }

    /// What the cmux Cloud submenu shows.
    public enum Cloud: Equatable, Sendable {
        /// No cmux account: the submenu offers Sign In.
        case signedOut
        /// The environment list is being read.
        case loading
        /// Cloud cannot be used here, and why (turned off, no Cloud backend in this build, a failed read).
        case unavailable(String)
        /// The team's environments, and the one this space has, if any.
        case environments([CloudEnvironment], current: String?)
    }

    static let cloudSignInActionID = ActionID(rawValue: "spaceComposer.computer.cloud.signIn")

    static func cloudActionID(of environment: String) -> ActionID {
        ActionID(rawValue: "spaceComposer.computer.cloud.\(environment)")
    }

    /// Adds the cmux Cloud submenu to `menu`, its rows in `registry`.
    func addCloud(_ cloud: Cloud, to menu: NSMenu, registry: ActionRegistry) {
        let parent = NSMenuItem(title: Strings.spaceComposerCloud, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: Strings.spaceComposerCloud)
        switch cloud {
        case .signedOut:
            registry.register(Action(id: Self.cloudSignInActionID, title: Strings.spaceComposerCloudSignIn) { [signInCloud] in signInCloud() })
            if let item = registry.makeMenuItem(for: Self.cloudSignInActionID) { submenu.addItem(item) }
        case .loading:
            submenu.addItem(Self.note(Strings.spaceComposerCloudLoading))
        case .unavailable(let reason):
            submenu.addItem(Self.note(reason))
        case .environments(let environments, let current):
            if environments.isEmpty { submenu.addItem(Self.note(Strings.spaceComposerCloudNoEnvironments)) }
            for environment in environments {
                let id = environment.id
                let actionID = Self.cloudActionID(of: id)
                registry.register(Action(id: actionID, title: environment.name) { [pickCloud] in pickCloud(id) })
                guard let item = registry.makeMenuItem(for: actionID) else { continue }
                item.state = current == id ? .on : .off
                submenu.addItem(item)
            }
        }
        parent.submenu = submenu
        if case .environments(_, let current?) = cloud { parent.state = current.isEmpty ? .off : .on }
        menu.addItem(parent)
    }

    /// A row that only says something: no action, never enabled.
    private static func note(_ text: String) -> NSMenuItem {
        let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }
}
