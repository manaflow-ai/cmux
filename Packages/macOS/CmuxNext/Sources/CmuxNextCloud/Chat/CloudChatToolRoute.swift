/// Where a Cloud chat's Terminal and Browser open (the header's buttons, the chat menu's New Terminal and New Browser,
/// cmux#55413, cmux#57249): on the chat's Cloud machine, never on this Mac.
///
/// The Browser is a cmux browser tab whose `localhost` is the machine's (remote localhost, through the machine's
/// `loopback-forward-v1`), not the machine's remote desktop: Open Desktop still shows that on its own. A chat in its
/// machine's workspace gets the pane's own browser tab, which is already the machine's; a Mac tab showing the chat in
/// place gets a browser tab beside it, bound to the machine. The Terminal of a chat whose workspace is the machine's
/// is the chat pane's own split, which already runs there; when a Mac tab shows the chat in place, it opens as a
/// remote-terminal tab in a right split beside that Mac tab (never creating or switching to another workspace), in the
/// chat's folder.
public nonisolated enum CloudChatToolRoute: Equatable, Sendable {
    /// As for a chat on this Mac: the chat pane's own split (a Cloud chat's workspace on its machine runs it there).
    case asLocal
    /// A browser tab beside the Mac tab that shows the chat, its localhost the machine's.
    case browserBeside
    /// A remote-terminal tab for the machine, in a split beside the Mac tab that shows the chat.
    case terminalBeside

    public enum Tool: Sendable { case terminal, browser, other }

    /// `onCloud`: the chat's tab is a Cloud machine's. `shownOnThisMac`: a Mac tab shows it in place.
    public static func resolve(_ tool: Tool, onCloud: Bool, shownOnThisMac: Bool) -> Self {
        guard onCloud else { return .asLocal }
        switch tool {
        case .browser: return shownOnThisMac ? .browserBeside : .asLocal
        case .terminal: return shownOnThisMac ? .terminalBeside : .asLocal
        case .other: return .asLocal
        }
    }
}

/// Which Cloud machine a person's new terminal or browser belongs to when it names no other place (cmux#57249): the pane
/// toolbar's Terminal and Browser, their keys, the palette and menu bar, Split Right / Split Down (Cmd-D, Cmd-Shift-D),
/// Split Browser and the New Tab page's picks. Every such path asks this one rule, whether the focused tab is a Cloud
/// chat, a Cloud machine's remote terminal, or a Cloud-bound browser tab, so none of them silently drops back to this Mac.
public nonisolated enum CloudChatFocus: Equatable, Sendable {
    /// Open as before: no Cloud tab is focused, or the open names its own place.
    case asBefore
    /// Open on the Cloud machine of chat tab `key` of machine `machine` (tools open beside a fronted chat).
    case cloudChat(machine: String, key: String)
    /// Open on Cloud machine `machine` from another tab of it on this Mac (a remote terminal or Cloud-bound browser).
    case cloudTab(machine: String)

    /// A tab a pane shows, as this rule needs it.
    public struct Shown: Equatable, Sendable {
        /// The tab's machine and id.
        public var machine: String, key: String
        /// The Cloud chat a Mac tab shows in place (``CloudFrontedChats``), as (machine, tab id).
        public var fronts: (machine: String, key: String)?
        /// The Cloud machine a Mac tab targets without fronting a chat (a remote terminal or Cloud-bound browser).
        public var cloudMachine: String?
        /// The tab's machine is a Cloud machine.
        public var onCloud: Bool
        /// The tab is an agent chat.
        public var isChat: Bool

        public init(machine: String, key: String, fronts: (machine: String, key: String)? = nil,
                    cloudMachine: String? = nil, onCloud: Bool, isChat: Bool) {
            (self.machine, self.key, self.fronts, self.cloudMachine, self.onCloud, self.isChat) = (machine, key, fronts, cloudMachine, onCloud, isChat)
        }

        public static func == (a: Self, b: Self) -> Bool {
            a.machine == b.machine && a.key == b.key && a.fronts?.machine == b.fronts?.machine && a.fronts?.key == b.fronts?.key
                && a.cloudMachine == b.cloudMachine && a.onCloud == b.onCloud && a.isChat == b.isChat
        }
    }

    /// `byPerson`: a person's own open (a click, key, menu or palette), not a script's. `namesPlace`: the open names its
    /// own place (beside an agent's caller, a divider's Insert New, an explicit tab of another pane). `shown`: the tab the
    /// pane shows.
    public static func resolve(byPerson: Bool, namesPlace: Bool, shown: Shown?) -> Self {
        guard byPerson, !namesPlace, let shown else { return .asBefore }
        if let front = shown.fronts { return .cloudChat(machine: front.machine, key: front.key) }
        if let cloudMachine = shown.cloudMachine { return .cloudTab(machine: cloudMachine) }
        return shown.onCloud && shown.isChat ? .cloudChat(machine: shown.machine, key: shown.key) : .asBefore
    }

    /// What a New Tab page opened from a Cloud tab opens on that tab's machine.
    public enum Pick: Equatable, Sendable {
        /// A terminal that types `typing` once made (nil: none).
        case terminal(typing: String?)
        /// A browser tab whose localhost is the machine's.
        case browser
    }

    /// A New Tab page pick from a Cloud tab, nil to pick as before. A Terminal pick runs its one line (`run`) or types
    /// it; a Browser pick (blank, web URL, localhost or search) opens a browser on the machine's localhost, while local
    /// internal pages (`cmux:`, `chrome:`, `file:`) keep local routing. Only what was typed in the page's field (`picked`)
    /// and replaces the page (not `keep`): its setup actions (a harness's Sign In, Install, Log In) and agent picks stay local.
    public static func pick(terminal: Bool, browser: Bool, text: String, run: Bool, keep: Bool, picked: Bool) -> Pick? {
        guard picked, !keep else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if terminal {
            guard run else { return .terminal(typing: text.isEmpty ? nil : text) }
            return trimmed.contains(where: \.isNewline) ? nil : .terminal(typing: trimmed.isEmpty ? nil : trimmed + "\n")
        }
        guard browser else { return nil }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("cmux:") || lower.hasPrefix("chrome:") || lower.hasPrefix("file:") { return nil }
        return .browser
    }

    /// Whether a browser URL with `scheme` (nil for blank) routes to a Cloud machine (never local files or internal pages).
    public static func routesBrowserScheme(_ scheme: String?) -> Bool {
        guard let scheme = scheme?.lowercased() else { return true }
        return scheme == "http" || scheme == "https"
    }
}
