/// A command of the instant create bench (`debug.new_tab {action: "bench_create", command}`): its wire name and the
/// key that drives it through the real key path (`debug.key`).
public enum BenchCreateCommand: String, CaseIterable, Sendable {
    case newWorkspace = "new_workspace"
    case newTab = "new_tab"
    case newTerminal = "new_terminal"
    case splitRight = "split_right"
    case splitDown = "split_down"
    case newBrowser = "new_browser"
    case linkRight = "link_right"
    case githubRight = "github_right"
    case diffRight = "diff_right"
    case splitBrowser = "split_browser"
    case dockRespawn = "dock_respawn"
    case headerTerminal = "header_terminal"
    case newTabURL = "newtab_url"
    case newColumn = "new_column"
    case newRow = "new_row"

    /// The key and its modifiers.
    public var key: (String, [String]) {
        switch self {
        case .newWorkspace: ("n", ["command"])
        case .newTab: ("t", ["command"])
        case .newTerminal: ("`", ["control"])
        case .splitRight: ("d", ["command"])
        case .splitDown: ("d", ["command", "shift"])
        case .newColumn: ("x", ["control", "command"])
        case .newRow: ("x", ["control", "shift", "command"])
        case .newBrowser, .linkRight, .githubRight, .diffRight, .splitBrowser, .dockRespawn, .headerTerminal, .newTabURL:
            ("l", ["command", "shift"])
        }
    }

    /// The command makes a new terminal pane, whose pixel marks the bench reads (``BenchPaneMarks``).
    public var makesPane: Bool {
        switch self {
        case .splitRight, .splitDown, .newColumn, .newRow: true
        case .newWorkspace, .newTab, .newTerminal, .newBrowser, .linkRight, .githubRight, .diffRight, .splitBrowser,
             .dockRespawn, .headerTerminal, .newTabURL: false
        }
    }
}
