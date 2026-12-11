import AppKit

extension SidebarListView {
    /// Whether a row that opens in this apply starts opaque: the row a person just asked for (Cmd-N: new to the list,
    /// selected, following their request). It is at full opacity in the press's own commit, and only its slot may still
    /// open; under load its fade from 0 kept it barely visible for several refreshes after the press. A new row nobody
    /// here asked for (an agent's, the CLI's, which does not take the selection) starts at 0 and fades in.
    func startsOpaque(_ key: SidebarRowKey) -> Bool {
        key == selectedRowKey && model.followsUserIntent
    }
}
