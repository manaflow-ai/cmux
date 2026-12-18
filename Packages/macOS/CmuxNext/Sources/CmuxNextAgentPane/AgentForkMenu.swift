public import AppKit
import CmuxNextActions

/// Destination choices are secondary to the one-step Fork action on every surface.
@MainActor public struct AgentForkMenu {
    public init() {}
    public static var title: String {
        "Fork Conversation To…"
    }

    static let destinations: [(AgentForkDestination, ActionID)] = AgentForkDestination.allCases.map { ($0, $0.actionID) }

    /// The tab context menu keeps only the four nearby split directions. The remaining fork
    /// destinations stay available through the palette and command actions.
    static let groups: [[AgentForkDestination]] = [[.right, .left, .up, .down]]

    public static func menu(perform: @escaping (AgentForkDestination) -> Void) -> NSMenu {
        let menu = NSMenu(title: title)
        for group in groups {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            for destination in group {
                guard let id = destinations.first(where: { $0.0 == destination })?.1,
                      let action = ActionCatalog.all.first(where: { $0.id == id }) else { continue }
                let label: String = switch destination {
                case .right: "Right"
                case .left: "Left"
                case .up: "Above"
                case .down: "Below"
                default: action.title
                }
                menu.addItem(AgentPaneMenuAction.item(label, symbol: action.symbol) {
                    perform(destination)
                })
            }
        }
        return menu
    }

    public static func item(perform: @escaping (AgentForkDestination) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.image = AgentPaneContextMenu.icon("arrow.branch")
        item.submenu = menu(perform: perform)
        return item
    }
}
