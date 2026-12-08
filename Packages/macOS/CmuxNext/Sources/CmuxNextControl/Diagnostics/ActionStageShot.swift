#if DEBUG || CMUX_BENCH_HOOKS
public import Foundation

/// What `debug.action_stages` (bench builds) compares for an action whose result is in the window's content: the
/// workspace the window shows and its focused pane, read in one turn.
///
/// The `expect` kinds it answers (``changed(_:since:)``): `workspace` (another workspace), `tab` (the focused pane
/// shows another tab), `tab_removed` (the tab it showed is gone), `pane_added`, `pane_removed`, `resized` (the focused
/// pane's frame), `zoom`, `name` (the workspace's), `pane_focus` (another pane of the workspace has the focus),
/// `tab_order` (the focused pane's tabs in another order), `tabs_closed` (fewer tabs, the same one shown) and
/// `tab_added` (a tab in its strip that was not there). The kinds for what is around the content are
/// ``ActionStageSurround``'s.
public struct ActionStageShot: Equatable, Sendable {
    /// The workspace the window shows.
    public var workspace: String?
    /// That workspace's name.
    public var name: String?
    /// The focused pane, by identity.
    public var pane: ObjectIdentifier?
    /// How many panes the workspace has.
    public var panes = 0
    /// The focused pane's selected tab.
    public var tab: String?
    /// The focused pane's tabs, in its strip's order.
    public var tabs: [String] = []
    /// A screen of the workspace is zoomed.
    public var zoomed = false
    /// The focused pane's frame.
    public var frame = CGRect.zero

    /// A shot of a window that shows nothing; the app fills it from the window.
    public init() {}

    /// Whether this shot shows `expect` applied since `before`. A kind it does not know never applies.
    public func changed(_ expect: String, since before: ActionStageShot) -> Bool {
        switch expect {
        case "workspace": workspace != nil && workspace != before.workspace
        case "tab": workspace == before.workspace && tab != nil && tab != before.tab
        case "tab_removed": before.tab.map { !tabs.contains($0) } ?? false
        case "pane_added": workspace == before.workspace && panes > before.panes
        case "pane_removed": workspace == before.workspace && panes < before.panes
        case "resized": pane == before.pane && frame != before.frame
        case "zoom": zoomed != before.zoomed
        case "name": workspace == before.workspace && name != before.name
        case "pane_focus": workspace == before.workspace && panes == before.panes && pane != nil && pane != before.pane
        case "tab_order": pane == before.pane && tabs != before.tabs && tabs.sorted() == before.tabs.sorted()
        case "tabs_closed": pane == before.pane && tab == before.tab && tabs.count < before.tabs.count
        case "tab_added": pane == before.pane && tabs.contains { !before.tabs.contains($0) }
        default: false
        }
    }
}
#endif
