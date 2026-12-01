import AppKit
import CmuxNextDesign

/// What one tab row of the workspace hover card says: its detail line and its trailing text, from the
/// tab's facts and the card's `WorkspaceTabHoverCardStyle`. Pure, so tests read it without a view.
struct WorkspaceTabHoverCardLine: Equatable {
    /// The muted line under (or after) the title; empty when the tab has no fact worth a line.
    var detail: String { parts.joined(separator: Self.separator) }
    /// The detail line's facts, in order.
    var parts: [String]
    /// Which of `parts` is the place (a folder or a host), the only part that may shorten to fit.
    var placeIndex: Int?
    /// The trailing column's text; nil when the style has none or the tab has no such fact.
    var trailing: String?
    /// The status word the line shows, for its tint; nil when idle.
    var stateWord: String?
    /// The row's title (`title(_:)`).
    var title = ""

    static let separator = " · "

    /// `machine`: where the tab's workspace runs, as the card names it; nil leaves the machine out (a tab
    /// elsewhere still names its own). The rules are cmux-layout-reducer's `sidebar_tab_hover_line`: the
    /// detail parts in the style's order, never the title or a part twice, the chat's running work first
    /// (Leo 2026-11-01, #30439), no bare kind word ("New Tab" over "Tab", Leo 2026-11-01). A refused call
    /// leaves the line empty under the tab's own title.
    init(_ tab: SidebarTab, style: WorkspaceTabHoverCardStyle, now: Date, machine: SidebarMachine? = nil) {
        let line = Self.rust(tab, style: style, now: now, machine: machine)
        parts = line?.parts ?? []
        placeIndex = line?.place_index
        trailing = line?.trailing
        stateWord = line?.state_word
        title = line?.title ?? tab.title
    }

    /// The detail line in at most `width` points of `font`: only the place shortens (Lawrence msg 19245:
    /// "not showing enough details per each"), keeping its last path component or its host's end; the
    /// state and the time never shorten.
    func detail(fitting width: CGFloat, font: NSFont) -> String {
        guard let placeIndex, Self.width(detail, font) > width else { return detail }
        var others = parts
        others[placeIndex] = ""
        let room = width - Self.width(others.joined(separator: Self.separator), font)
        var fitted = parts
        fitted[placeIndex] = Self.fit(place: parts[placeIndex], width: room, font: font)
        return fitted.joined(separator: Self.separator)
    }

    /// `place` in `width` points: whole when it fits, else its leading part, an ellipsis and its last path
    /// component ("~/fun/…/macOS"); a component or host too long alone loses its middle ("cmux-…-next").
    static func fit(place: String, width: CGFloat, font: NSFont) -> String {
        guard Self.width(place, font) > width else { return place }
        let components = place.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if components.count > 1, let last = components.last, !last.isEmpty {
            let tail = "/" + last
            var head = String(place.dropLast(tail.count))
            while !head.isEmpty, Self.width(head + "…" + tail, font) > width { head.removeLast() }
            if !head.isEmpty { return head + "…" + tail }
            if Self.width("…" + tail, font) <= width { return "…" + tail }
            return middle(last, width: width, font: font)
        }
        return middle(place, width: width, font: font)
    }

    /// `text` with its middle cut to fit `width` (at least its first and last characters).
    private static func middle(_ text: String, width: CGFloat, font: NSFont) -> String {
        var head = text.count / 2, tail = text.count - head
        func make() -> String { String(text.prefix(head)) + "…" + String(text.suffix(tail)) }
        while (head > 1 || tail > 1), Self.width(make(), font) > width {
            if head >= tail { head -= 1 } else { tail -= 1 }
        }
        return make()
    }

    private static func width(_ text: String, _ font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    /// One fact of `tab` as the card writes it; nil when the tab has none (the rule's trailing column, which
    /// skips no repeat).
    static func text(_ field: WorkspaceTabHoverCardStyle.Field, of tab: SidebarTab, now: Date, machine: SidebarMachine? = nil,
                     style: WorkspaceTabHoverCardStyle = .standard) -> String? {
        var one = style
        (one.detail, one.trailing) = ([], field)
        return rust(tab, style: one, now: now, machine: machine)?.trailing
    }

    /// The title a tab row shows: a blank page reads "New Tab" (the owner, on the gallery); an agent chat's
    /// session name without its lane prefix, a title with spaces whole (Leo 2026-11-02).
    static func title(_ tab: SidebarTab) -> String {
        var none = WorkspaceTabHoverCardStyle.standard
        none.detail = []
        return rust(tab, style: none, now: nil, machine: nil)?.title ?? tab.title
    }

    private struct Wire: Encodable {
        struct Tab: Encodable {
            var title: String, kind: String, state: String, folder: String?, host: String?, path: String?, branch: String?
            var model: String?, command: String?, machine: String?, age: String?, work: String?
        }
        struct Style: Encodable { var detail: [String]; var trailing: String?; var names_local_machine: Bool }
        struct Machine: Encodable { var kind: String; var name: String }
        struct Words: Encodable {
            var this_mac = Strings.hoverCardThisMac, cloud = Strings.hoverCloud, new_tab = Strings.hoverCardNewTab
            var paused = Strings.activityPaused, working = Strings.priorityWorking, done = Strings.activityDone
            var activity: String?
            var kind_terminal = Strings.hoverCardKindTerminal, kind_remote_terminal = Strings.hoverCardKindRemoteTerminal
            var kind_browser = Strings.hoverCardKindBrowser, kind_agent_chat = Strings.hoverCardKindAgentChat
            var kind_tab = Strings.hoverCardKindTab
        }
        var tab: Tab, style: Style, machine: Machine?, words: Words
    }

    private struct Reply: Decodable { var parts: [String]; var place_index: Int?; var trailing: String?; var state_word: String?; var title: String }

    /// One `sidebar_tab_hover_line` call; the app makes the age text and the running-work line, the rules the rest.
    private static func rust(_ tab: SidebarTab, style: WorkspaceTabHoverCardStyle, now: Date?, machine: SidebarMachine?) -> Reply? {
        let wire = Wire(
            tab: .init(title: tab.title, kind: kindName(tab.kind), state: stateName(tab.state), folder: tab.folder, host: tab.host,
                       path: tab.path, branch: tab.branch, model: tab.model, command: tab.command, machine: tab.machine,
                       age: now.flatMap { now in tab.lastActivity.flatMap { WorkspaceHoverCardContent.age(since: $0, now: now) } },
                       work: WorkspaceHoverCardWork.counts(subagents: tab.subagentsRunning, commands: tab.commandsRunning)),
            style: .init(detail: style.detail.map { String(describing: $0) }, trailing: style.trailing.map { String(describing: $0) },
                         names_local_machine: style.namesLocalMachine),
            machine: machine.map { .init(kind: $0.kind.rawValue, name: $0.name) }, words: .init(activity: Strings.activity(tab.state)))
        return RustSidebarClient.call("sidebar_tab_hover_line", wire, as: Reply.self)
    }

    private static func kindName(_ kind: SidebarTabKind) -> String {
        switch kind {
        case .terminal: "terminal"
        case .browser: "browser"
        case .remoteTerminal: "remote_terminal"
        case .conversation: "conversation"
        case .agentChat: "agent_chat"
        case .newTab: "new_tab"
        case .other: "other"
        }
    }

    private static func stateName(_ state: StatusIndicatorState) -> String {
        switch state {
        case .idle: "idle"
        case .busy: "busy"
        case .paused: "paused"
        case .working: "working"
        case .waiting: "waiting"
        case .error: "error"
        case .success: "success"
        }
    }
}
