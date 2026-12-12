public import CmuxNextActions
public import CmuxNextDaemon
import CmuxNextLayout

extension TabGroupWrites {
    /// The rows of a tab's Add Tab to Group submenu: the groups it can join (``joinable(by:in:)``), named as the
    /// strip names them. The submenu then ends with Add Tab to New Group (`ContextMenuEssentials.choiceTrailers`),
    /// so it opens with no group to join too (Leo 2026-11-30, ask-19154153e8: "you cant group horizontal tabs").
    ///
    /// - Parameters:
    ///   - tab: The right-clicked tab.
    ///   - store: The store of `tab`'s own machine.
    /// - Returns: One case per joinable group, its id the action's `group` value.
    @MainActor public static func joinChoices(for tab: TabModel, in store: DaemonStore) -> ActionTargetChoices {
        ActionTargetChoices(cases: joinable(by: tab, in: store).map { ActionEnumCase(value: $0.id.rawValue, title: ScreenStrings.groupName($0.name)) })
    }
}
