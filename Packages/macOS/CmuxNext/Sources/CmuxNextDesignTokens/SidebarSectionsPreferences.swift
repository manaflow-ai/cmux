public import CmuxNextCompat

/// The sidebar section settings in cmux.json (`sidebar.sectionLook`,
/// `sidebar.topBandMaxShare`, `sidebar.bottomBandMaxShare`,
/// `sidebar.pinnedBandsScroll` and
/// `sidebar.workspaceRow.*`; plans/cmux-next/sidebar-sections.md 7).
/// `sidebar.showChats` lists every chat (All chats) on the New Tab page, where All chats moved
/// from the sidebar (cx-n0i9); on by default (cx-xub5).
/// `sidebar.minimalMode`: which pinned bands hide until the pointer is over
/// the sidebar (R54).
public nonisolated enum SidebarMinimalMode: String, Hashable, Sendable, CaseIterable {
    case off
    /// The bottom band: the Settings and account row.
    case bottom
    case top
    case both

    public var hidesTop: Bool { self == .top || self == .both }
    public var hidesBottom: Bool { self == .bottom || self == .both }
}

/// `sidebar.style` (Lawrence 2026-10-21: "a minimal custom design for the sidebar that is
/// thinner and takes up virtually 0 horizontal space"; plans/cmux-next/minimal-sidebar.md).
public nonisolated enum SidebarLayoutStyle: String, Hashable, Sendable, CaseIterable {
    /// The sidebar at the user's width, beside the content (the default).
    case standard
    /// A few-point rail of workspace ticks beside the content; pointing at it
    /// opens the full sidebar over the content, which never moves.
    case rail
}

/// `sidebar.groupBy`: how the Projects list buckets its loose workspaces
/// (Leo 2026-10-06).
public nonisolated enum SidebarGroupBy: String, Hashable, Sendable, CaseIterable {
    case none
    /// A header per folder: the front tab's working directory.
    case folder
    /// Projects and Recents, as the ChatGPT app's sidebar (Lawrence 2026-11-05): every group under a
    /// "Projects" header (the first five, then "Show N more"), then every workspace in no group under
    /// "Recents", the newest activity first.
    case recents
}

public nonisolated struct SidebarSectionsPreferences: Hashable, Sendable {
    /// The document projection overrides from `sidebar.sections` and
    /// `sidebar.workspaces`. The document remains the persistence owner;
    /// these values only choose what the native view projects.
    public var projection = SidebarProjectionCustomization.defaults
    /// A `SectionsLookVariant` raw value (CmuxNextSidebar); unknown = quiet.
    public var look: String
    /// Share of the sidebar height the band above the list takes before it
    /// scrolls inside.
    public var topBandMaxShare: Double
    /// Share for the band below the list.
    public var bottomBandMaxShare: Double
    /// False: the bands never scroll; the list shrinks instead (to a
    /// minimum of three rows).
    public var pinnedBandsScroll: Bool
    /// `sidebar.groupByComputer`: one workspace section per computer, each
    /// under its header. Off (the default) shows one list of workspaces with
    /// no computer headers; a workspace of another computer names it on its
    /// second line.
    public var groupsByComputer = false
    /// `workspaces.autoName` (hq#1957): a workspace the user never named
    /// takes its front tab's name (a page's, a chat's, a terminal's). On by default.
    public var autoNamesWorkspaces = true
    /// What each workspace row shows (`sidebar.workspaceRow.*`): by default
    /// the name, the user's icon and the unread/attention mark only
    /// (SIDEBAR-ROWS-MINIMAL-AND-CUSTOMIZABLE).
    public var workspaceRow = WorkspaceRowPreferences.defaults
    /// The workspace list (Projects) shows; its header's menu hides it (`sidebar.showProjects`).
    public var showProjects = true
    /// The Projects menu's Group By (`sidebar.groupBy`).
    public var groupBy: SidebarGroupBy = .none
    /// `sidebar.folderlessUngrouped`: under Group by Folder, rows with no folder sit at the end of the list with no
    /// No Folder header. Off by default (the header shows).
    public var folderlessUngrouped = false
    /// Show All Chats on New Tab: the New Tab page's Threads and Console styles list every
    /// chat on this device; off, the recent chats only (Lawrence 2026-10-09: on by default). The
    /// key keeps its `sidebar.` name from when All chats was a sidebar section (cx-n0i9).
    public var showChats = true
    /// The bottom band's pieces (cx-wab7m): each hides from its own right-click menu and comes
    /// back from the band's (`sidebar.showSpaces`: the spaces dots; `sidebar.showProfileControl`:
    /// the profile button).
    public var showSpaces = true
    public var showProfileControl = true
    /// `sidebar.showSearchButton`: the footer's Search button after the profile avatar
    /// (plans/cmux-next/sidebar-search.md). On by default; off hides the button only.
    public var showSearchButton = true
    /// `sidebar.footerIcons`: Settings, Source Control and Usage buttons on the footer line before Search. Off by default; a look turns it on.
    public var footerIcons = false
    /// `sidebar.folderHeader.badge`: a Group by Folder header starts with a colored badge of its initials. Off by default.
    public var folderHeaderBadge = false
    /// `sidebar.showLiveToggle`: the footer's Live button after the profile avatar (Leo 2026-11-24: "an icon
    /// maybe toggle somewhere omnipresent... say the bottom left of the sidebar area"). Off by default
    /// (Lawrence 2026-11-25: "keep things as minimal as possible"); off hides the button only.
    public var showLiveToggle = false
    /// `presence.live`: whether this Mac is live to teammates and agents. The Live button shows and flips it.
    public var presenceLive = false
    /// `sidebar.showNewWorkspaceChooser`: the titlebar's chevron beside the + that opens the New
    /// Workspace chooser. Off by default (Lawrence 2026-10-30: "by default i dont want to have
    /// workspace titlebar dropdowns at all, i just want to have linear list of workspaces"): the +
    /// stands alone, and its right-click menu still holds the same chooser.
    public var showNewWorkspaceChooser = false
    /// The sidebar prototypes Leo asked for as first-class toggles instead of palette or Debug
    /// switches (2026-10-21: "They're just toggles in the app store area"), each off by default and
    /// on when its key or its Debug tunable is (`SidebarFeatures`):
    /// `sidebar.workspacesAsTabs`, one line per workspace and Cmd-Shift-[ / ] step workspaces;
    public var workspacesAsTabs = false
    /// `sidebar.chromeGroups`, a group's chip joined to a thicker rail with a clipped join and a rounded end;
    public var chromeGroups = false
    /// `sidebar.sideBySide`, a row press navigates on release, so a held row drags onto a pane's
    /// edge to show its workspace beside the shown one.
    public var sideBySide = false
    /// `sidebar.noFade`: the whole left sidebar shows with no edge fade, and the bottom profile and
    /// search bar hides (Lawrence 2026-10-26). Off by default: the edges fade and the bar shows.
    public var noFade = false
    /// `sidebar.controlsOnHover` (Show Sidebar Controls Only on Hover, Lawrence 2026-10-27): the sidebar's New Workspace
    /// button, spaces strip, profile control and Search button show only while the pointer is over
    /// the sidebar. Off by default: they always show.
    public var controlsOnHover = false
    /// `sidebar.floatOnHover` (Lawrence 2026-11-08): with the sidebar hidden, the pointer resting on
    /// the window's sidebar edge floats the sidebar over the content until the pointer leaves it.
    /// On by default.
    public var floatOnHover = true
    /// Minimal mode (`sidebar.minimal`, cx-w1r5; Lawrence 2026-10-09: "some
    /// people like minimal mode"): the window's chrome hides until hover
    /// (``hidesControlsUntilHover``). It never changes density (Lawrence
    /// 2026-11-15: "minimal mode should not change density at all"): rows,
    /// headers and section looks are as `sidebar.density` makes them.
    public var minimal = false
    /// Whether the window's hover chrome hides until the pointer is over it: Minimal Mode (user
    /// 2026-11-15: "only when minimal mode is enabled, we should hide the buttons, spaces, and bottom
    /// left profile picture, and sidebar buttons and back/forth and plus buttons in sidebar, unless user
    /// is hovered on sidebar/hovered on tabbar"), or the older sidebar-only Show Sidebar Controls Only on
    /// Hover. Off (the default), every button shows at rest; only a tab's or a workspace's close X waits
    /// for hover.
    public var hidesControlsUntilHover: Bool { minimal || controlsOnHover }
    /// `sidebar.detailedStatusIcons`: a workspace row's badge draws each state apart (working,
    /// waiting for input, error, done, as agents and OSC 7501 programs report them). Off by default:
    /// the row says Working (one spinner) or Ready (the blue dot) only (Lawrence 2026-10-18).
    public var detailedStatusIcons = false
    /// `sidebar.showTimestamps`: workspace rows show when they last changed (a time today, else an
    /// age such as `3d`) on the name's line. Off by default (Lawrence 2026-10-19: "By default in the
    /// sidebar, we should never show timestamps"); the hover card keeps its times either way.
    public var showTimestamps = false
    /// `sidebar.relativeTimestamps`: with `showTimestamps` on, a change today reads as its age (`5m`,
    /// `2h`, as the Codex app and T3 Code label chats), not its time. Off by default: today's changes
    /// show their time, as before.
    public var relativeTimestamps = false
    /// `sidebar.settleFinished`: an agent chat whose last turn finished and that the person has read folds into a
    /// "Settled (N)" row at the end of its list until its next turn, question or failure (the rule is Rust's,
    /// `cmux-layout-reducer` `settle`). Off by default; the Studio look turns it on.
    public var settleFinished = false
    /// `sidebar.showReadyDot`: a finished chat the person has not read shows the row badge's Ready glyph, the blue
    /// dot. On by default; off, errors, needs-you and Working still show (the claude-code-app recipe turns it off).
    public var showReadyDot = true
    /// `sidebar.showKeycaps`: with `sessionTree` on, the first rows show their Command-number keycap. On by default;
    /// the claude-code-app recipe turns it off, as the Claude desktop app's Code tab draws none.
    public var showKeycaps = true
    /// `sidebar.showAgentSessions`: sessions another session's agent started list in the sidebar, each nested under
    /// the row of the session that started it. Off by default: they draw no row (Leo 2026-11-25 about the nested
    /// helper sessions: "idk who asked for those in teh sidebar. it's weird"), except one that waits on the person
    /// (a permission or a question) and one the person opened (selected); the parent chat lists them all.
    public var showAgentSessions = false
    /// `sidebar.showColors`: the sidebar draws workspace and group colors. Off draws none (a
    /// workspace's swatch goes, its symbol or emoji stays; a group draws as one with no color)
    /// and keeps every stored color (Lawrence 2026-10-22: "need to be able to remove all
    /// workspace colors"). On by default.
    public var showColors = true
    /// `workspaceColors.indicatorStyle` (#25653): a workspace's color as a glass tint of its row (the
    /// default since 2026-12-05, Lawrence's pick in #75022), its row's dot, a leading rail (classic's
    /// look; Lawrence 2026-11-09, "red dot on left feels weird") or the whole row's fill. `showColors`
    /// off draws none of them.
    public var workspaceColorIndicator: WorkspaceColorIndicatorStyle = .glass
    /// `sidebar.showLocalMachine`: with more than one machine listed, this Mac's workspace rows
    /// carry its machine mark too. Off by default (Leo 2026-10-20): only another machine's rows
    /// are marked, since that is the news; this Mac is where a row runs unless it says otherwise.
    public var showLocalMachine = false
    /// `sidebar.groupHeader.memberCount`: a collapsed group's header shows how many workspaces it
    /// holds after its name. Off by default (Lawrence 2026-10-20: "All we care about is the
    /// loading"); the header shows only its loading spinner.
    public var groupHeaderMemberCount = false
    /// `sidebar.groupHeader.unreadCount`: a collapsed group's header shows its members' unread
    /// total on the right. Off by default, as ``groupHeaderMemberCount``.
    public var groupHeaderUnreadCount = false
    /// `sidebar.groupHeader.background`: Automatic draws a visible header band and a rail beside the members.
    public var groupHeaderBackground: SidebarGroupBackgroundStyle = .auto
    /// `sidebar.groupPalette` (``GroupPalette``): where group colors come from, and whether a new group takes the
    /// palette's next color. Pure glass by default: a new group has no color until a person picks one.
    public var groupPalette: GroupPalette = .glass
    /// `sidebar.groupGradient` (``GroupGradient``): the gradient the ``GroupPalette/gradient`` palette steps through.
    public var groupGradient: GroupGradient = .sunset
    /// Compact (the default), comfortable or expanded workspace rows
    /// (`sidebar.density`); minimal mode does not change them.
    public var density: SidebarDensity = .compact
    /// How large the list's text, leading glyphs and rows are (`sidebar.textSize`, ``SidebarTextSize``):
    /// the original size by default; Larger matches the ChatGPT app's sidebar.
    public var textSize: SidebarTextSize = .standard
    /// What the profile button at the sidebar's foot opens (`sidebar.profileMenu.style`,
    /// ``SidebarProfileMenuStyle``): cmux's app menu by default; Account puts accounts and switching first.
    public var profileMenuStyle: SidebarProfileMenuStyle = .app
    /// Pinned bands that hide until the pointer is over the sidebar (R54).
    /// Off by default: a fresh profile's sidebar is pinned, its Settings and
    /// account band always shown; hover-reveal is opt-in (Leo 2026-10-11).
    public var minimalMode: SidebarMinimalMode = .off
    /// Cmd-1…9 and Cmd-Ctrl-[ / ] (`sidebar.numbering`, `sidebar.cmd9`,
    /// `sidebar.stepping`, `sidebar.steppingWraps`).
    public var navigation = SidebarNavigationSettings.defaults
    /// The "Did you know" tip card above the footer (`sidebar.cards.tips`,
    /// BOTTOM-LEFT-CARDS K1). The update card always shows when an update
    /// is staged.
    public var showsTips = true
    /// The Priority view (`sidebar.priorityView.enabled`): an optional App Store item, off by
    /// default. On, a bell in the sidebar's titlebar row shows or hides it.
    public var priorityViewEnabled = false
    /// `sidebar.priorityView.shown`: the bell's state, whether the installed Priority view shows
    /// at the top of the sidebar. Off, the sidebar is unchanged.
    public var priorityViewShown = true
    /// `sidebar.priorityView.filters`: All, Waiting, Unread and Running chips with counts under the
    /// Priority header, and Mark All as Read (the Codex app's activity list). Off by default.
    public var priorityViewFilters = false
    /// `sidebar.priorityView.showIdle`: idle chats list under the others (default). Off, the view
    /// lists only chats that need the person or run a turn, pinned and dragged ones aside.
    public var priorityViewShowIdle = true
    /// `sidebar.priorityView.statusWords`: each Priority row says its state in words ("Needs you",
    /// "Done", "Working 5m"). Off by default: the status mark alone.
    public var priorityViewStatusWords = false
    /// `sidebar.sessionTree` (Claude desktop's Code tab): a workspace started by another
    /// workspace's agent lists under it on a thin line, rows carry their pull requests, and the
    /// first rows their Command-number keycaps. Off by default: it changes the list's look.
    public var sessionTree = false
    /// `sidebar.workspaceListApp`: the id of an installed extension that draws the whole workspace
    /// list (`cmux.sidebar/1`). Nil (the default) draws the built-in list, which also shows while the
    /// extension loads, fails or is removed.
    public var workspaceListApp: String?
    /// `sidebar.style`: the standard sidebar (default) or the thin rail.
    public var style: SidebarLayoutStyle = .standard
    /// `sidebar.nav`: the nav block a look puts at the top of the sidebar, one plain row per cmux action
    /// (Codex's New chat, Search, Pull requests). Empty by default: no block, today's sidebar.
    public var nav: [SidebarNavRow] = []

    public init(look: String = "quiet", topBandMaxShare: Double = 1.0 / 3.0, bottomBandMaxShare: Double = 0.25,
                pinnedBandsScroll: Bool = true) {
        self.look = look
        self.topBandMaxShare = topBandMaxShare
        self.bottomBandMaxShare = bottomBandMaxShare
        self.pinnedBandsScroll = pinnedBandsScroll
    }

    public static let defaults = SidebarSectionsPreferences()
    /// The two shares together leave at least this much for the list.
    public static let maxShareSum = 0.8
}

/// Settings > Advanced > Experiments, `experiments.agentBadges` and `experiments.agentBadgesBeam` (taste build 5,
/// 2026-11-19): agent counts and status on the tab strip and the sidebar. `off` (the default) is the shipped tabs and
/// rows. `pills`: a tab shows a neutral count pill (unread agent messages plus pending approvals) in a slot its width
/// always reserves, so no tab moves as the count comes and goes, and a sidebar row shows one tinted status pill
/// (Running, Needs approval, Done). `beam`: `pills`, plus a thin light that travels along the edge of a row whose agent
/// is running.
public nonisolated enum AgentBadgesExperiment: String, Hashable, Sendable, CaseIterable {
    case off
    case pills
    case beam

    /// The arm the two switches pick (`CmuxConfigSnapshot.experimentSwitches`, keyed by the path's last part): the
    /// beam switch does nothing while Agent Badges is off.
    /// The rule is Rust's (cmux-design-core `tokens.layout_agent_badges`); only the settings applier asks it.
    public init(switches: [String: Bool]) {
        // Rust names only these three arms (same raw values).
        self = Self(rawValue: AgentBadgesWire.ask(switches).experiment) ?? .off
    }

    /// Whether tabs and rows draw the pills.
    public var showsPills: Bool { AgentBadgesWire.looks[self]?.showsPills ?? false }
    /// Whether a running row draws the edge beam.
    public var showsBeam: Bool { AgentBadgesWire.looks[self]?.showsBeam ?? false }
}

/// `tokens.layout_agent_badges` on the wire, and each arm's look, read once (rows read it as they draw).
private nonisolated struct AgentBadgesWire {
    init() {}

    struct Request: Encodable {
        let switches: [String: Bool]
    }

    struct Reply: Decodable, Sendable {
        let experiment: String
        let showsPills: Bool
        let showsBeam: Bool
    }

    static func ask(_ switches: [String: Bool]) -> Reply {
        DesignCore.value("tokens.layout_agent_badges", Request(switches: switches), as: Reply.self,
                         else: Reply(experiment: AgentBadgesExperiment.off.rawValue, showsPills: false, showsBeam: false))
    }

    /// The arm's look, from the switches that pick each arm.
    static let looks: [AgentBadgesExperiment: Reply] = {
        let picks: [[String: Bool]] = [[:], ["agentBadges": true], ["agentBadges": true, "agentBadgesBeam": true]]
        var looks: [AgentBadgesExperiment: Reply] = [:]
        for switches in picks {
            let reply = ask(switches)
            if let arm = AgentBadgesExperiment(rawValue: reply.experiment) { looks[arm] = reply }
        }
        return looks
    }()
}
