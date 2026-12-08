#if DEBUG || CMUX_BENCH_HOOKS
public import CmuxNextSettings

/// What `debug.action_stages` (bench builds) compares for an action whose result is around the window's content: the
/// sidebar, a workspace's row, a group, the window itself, the app's windows and the palette.
///
/// The `expect` kinds it answers (``kinds``, ``changed(_:since:)``): `sidebar` (shown, hidden, or its rail opened),
/// `row` (the target workspace's sidebar row: it moved, left the list or came back, or its archived mark changed, which
/// is what a pin, an unpin, an archive, a restore and a move up or down show), `group_fold` (the target group folded or
/// unfolded), `full_screen`, `window_added`, `window_removed`, `palette` (opened or closed) and `palette_query` (its
/// filter text). The `content` modes it answers (``settles(_:)``): `transition` (no full screen transition runs) and
/// `palette` (the palette's rows are the ones ranked for its text).
///
/// The stage timer reads one of these inside the time it measures, so the app fills the polled fields from stored
/// state or one lookup by id, never from a walk of the workspaces. ``groupRows``, ``rowGroup`` and ``spaces`` are
/// filled for a `{read: true}` request only (``read(workspace:panes:tab:tabs:contentKind:)``): a bench row checks what
/// it starts from, and what it left, against them.
public struct ActionStageSurround: Equatable, Sendable {
    /// A main window and the space it shows.
    public struct Window: Equatable, Sendable {
        /// The window's id.
        public var id: String
        /// The id of the space the window shows.
        public var space: String

        /// A window `id` that shows `space`.
        public init(id: String, space: String) {
            self.id = id
            self.space = space
        }
    }

    /// The `expect` kinds this value answers; every other kind is ``ActionStageShot``'s.
    public static let kinds: Set<String> = ["sidebar", "row", "group_fold", "full_screen", "window_added", "window_removed", "palette", "palette_query"]

    /// The sidebar is hidden.
    public var sidebarHidden = false
    /// The hidden sidebar's rail is open.
    public var railOpen = false
    /// The target workspace's place in the sidebar's order; nil when it is not listed, or the target is no workspace.
    public var rowPosition: Int?
    /// The target workspace's row is archived; nil without such a row.
    public var rowArchived: Bool?
    /// The target group is folded; nil when the sidebar shows no such group.
    public var groupFolded: Bool?
    /// The window is full screen.
    public var fullScreen = false
    /// The window is entering or leaving full screen.
    public var inTransition = false
    /// How many main windows the app has.
    public var windows = 0
    /// The palette is open.
    public var paletteOpen = false
    /// The palette's filter text.
    public var paletteQuery = ""
    /// The palette is still ranking rows for its text.
    public var paletteRanking = false
    /// For a `read`: how many rows the target group holds.
    public var groupRows: Int?
    /// For a `read`: the group the target workspace is in.
    public var rowGroup: String?
    /// For a `read`: each main window, in the order `window` indexes.
    public var spaces: [Window] = []

    /// A read of an app that shows nothing; the app fills it from the window.
    public init() {}

    /// Whether this read shows `expect` applied since `before`. A kind it does not know never applies.
    public func changed(_ expect: String, since before: ActionStageSurround) -> Bool {
        switch expect {
        case "sidebar": sidebarHidden != before.sidebarHidden || railOpen != before.railOpen
        case "row": rowPosition != before.rowPosition || rowArchived != before.rowArchived
        case "group_fold": groupFolded != nil && groupFolded != before.groupFolded
        case "full_screen": fullScreen != before.fullScreen
        case "window_added": windows > before.windows
        case "window_removed": windows < before.windows
        case "palette": paletteOpen != before.paletteOpen
        case "palette_query": paletteOpen && paletteQuery != before.paletteQuery
        default: false
        }
    }

    /// Whether `content` mode `mode` is one this value answers (``settled(_:)``).
    public static func settles(_ mode: String?) -> Bool { mode == "transition" || mode == "palette" }

    /// The content probe of mode `palette` (its rows are ranked) and of `transition` (no full screen transition runs).
    public func settled(_ mode: String?) -> Bool { mode == "palette" ? !paletteRanking : !inTransition }

    /// The polled fields: the reply's `after`, and part of a `read`.
    public var json: [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        out["sidebar_hidden"] = JSONValue.bool(sidebarHidden)
        out["rail_open"] = JSONValue.bool(railOpen)
        out["row_position"] = rowPosition.map { JSONValue.number(Double($0)) } ?? JSONValue.null
        out["row_archived"] = rowArchived.map { JSONValue.bool($0) } ?? JSONValue.null
        out["group_folded"] = groupFolded.map { JSONValue.bool($0) } ?? JSONValue.null
        out["full_screen"] = JSONValue.bool(fullScreen)
        out["in_transition"] = JSONValue.bool(inTransition)
        out["window_count"] = JSONValue.number(Double(windows))
        out["palette_open"] = JSONValue.bool(paletteOpen)
        out["palette_query"] = JSONValue.string(paletteQuery)
        return out
    }

    /// The answer to `{read: true}`: ``json``, the fields of a `read` and the focused pane's part (the workspace the
    /// window shows, its pane count, the focused pane's selected tab, its tabs and the kind of its content).
    public func read(workspace: String?, panes: Int, tab: String?, tabs: [String], contentKind: String?) -> JSONValue {
        var out = json
        out["read"] = JSONValue.bool(true)
        out["workspace"] = workspace.map { JSONValue.string($0) } ?? JSONValue.null
        out["panes"] = JSONValue.number(Double(panes))
        out["tab"] = tab.map { JSONValue.string($0) } ?? JSONValue.null
        out["tabs"] = JSONValue.array(tabs.map { JSONValue.string($0) })
        out["content_kind"] = contentKind.map { JSONValue.string($0) } ?? JSONValue.null
        out["group_rows"] = groupRows.map { JSONValue.number(Double($0)) } ?? JSONValue.null
        out["row_group"] = rowGroup.map { JSONValue.string($0) } ?? JSONValue.null
        out["windows"] = JSONValue.array(spaces.map { JSONValue.object(["id": JSONValue.string($0.id), "space": JSONValue.string($0.space)]) })
        return JSONValue.object(out)
    }
}
#endif
