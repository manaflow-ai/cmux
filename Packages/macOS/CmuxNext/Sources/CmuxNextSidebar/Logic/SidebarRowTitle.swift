public import CmuxNextDesign
import Foundation

/// What a workspace row's name says (Debug Settings `sidebar.rowTitle`). Leo 2026-10-26: "Can we
/// say, like, the name of the workspace can kind of be considered the root? ... Your currently
/// focused tab within the workspace. So then you have a workspace name and then you have the tab
/// name, and they can be shown together on the sidebar, potentially." The workspace name stays the
/// default; the other modes are toggles to try.
public nonisolated enum SidebarRowTitleMode: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// The workspace name alone (the shipped row).
    case workspace
    /// "Workspace › Focused tab": the workspace is the root, the focused tab follows it.
    case breadcrumb
    /// The focused tab's name alone; the hover card still names the workspace.
    case focusedTab
    /// "Workspace › Focused tab · Other tab · …", cut off at the row's end.
    case allTabs

    public var tunableTitle: String {
        switch self {
        case .workspace: "Workspace only"
        case .breadcrumb: "Workspace › focused tab"
        case .focusedTab: "Focused tab only (workspace on hover)"
        case .allTabs: "Workspace › all tabs"
        }
    }
}

nonisolated extension SidebarRowTitleMode {
    /// Between the workspace (the root) and its tab.
    public static let crumb = " › "
}

/// The name a workspace row draws under `SidebarRowTitleMode`, from the workspace's name, its tabs
/// as the tab list titles them and its focused tab (`focusedTab`).
nonisolated extension SidebarWorkspace {
    /// The row's name. `inheritsSingleChat`: a workspace whose one tab is an agent chat shows the
    /// chat's name alone in every mode (Leo: "either you can just directly inherit the thing if
    /// it's only that one agent chat"). A tab named like the workspace is not repeated: automatic
    /// workspace names follow the focused chat's title (cmux#25416), so "Fix login › Fix login"
    /// would say one name twice. The rule runs in Rust (`sidebar_row_content::title::row_title`).
    public func rowTitle(_ mode: SidebarRowTitleMode, inheritsSingleChat: Bool = false) -> String {
        // A placeholder's empty name draws the loading bar; it gains no crumbs.
        guard !title.isEmpty, mode != .workspace || inheritsSingleChat else { return title }
        return titled(mode, inheritsSingleChat)?.title ?? title
    }

    /// What VoiceOver reads for the row's name: a name without the workspace (the focused tab
    /// alone, an inherited chat name) still says its workspace first.
    public func spokenRowTitle(_ mode: SidebarRowTitleMode, inheritsSingleChat: Bool = false) -> String {
        guard !title.isEmpty, mode != .workspace || inheritsSingleChat else { return title }
        return titled(mode, inheritsSingleChat)?.spoken ?? title
    }

    /// `shown` (a `rowTitle`) says the workspace's name: it is the name, or the name's breadcrumb.
    /// A tab that only starts with the name ("Project setup" in "Project") does not.
    public func namesWorkspace(_ shown: String) -> Bool {
        shown == title || shown.hasPrefix(title + SidebarRowTitleMode.crumb)
    }

    private struct TitleWire: Encodable {
        struct Tab: Encodable { var id: String, title: String, chat: Bool }
        let op = "row_title"
        var mode: String, title: String, tabs: [Tab], focused: String?, inherits_single_chat: Bool
    }

    private struct Titled: Decodable { var title: String, spoken: String }

    private func titled(_ mode: SidebarRowTitleMode, _ inherits: Bool) -> Titled? {
        let tabs = tabs.map { TitleWire.Tab(id: $0.id.rawValue, title: $0.title, chat: $0.kind.isChat) }
        let request = TitleWire(mode: mode.rawValue, title: title, tabs: tabs, focused: focusedTab?.rawValue,
                                inherits_single_chat: inherits)
        return RowContentFFI.call(request, as: Titled.self)
    }
}

nonisolated extension SidebarTabKind {
    /// An agent chat or a Home conversation: a tab a workspace may take its name from.
    var isChat: Bool {
        switch self {
        case .agentChat, .conversation: true
        case .terminal, .browser, .remoteTerminal, .newTab, .other: false
        }
    }
}
