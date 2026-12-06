public import CmuxNextAgentPanePlacement
import CmuxNextDesign
public import CmuxNextSettings
public import Foundation

/// The kinds the new tab page offers in its Terminal | Browser | Agent switch.
public nonisolated enum AgentPaneTabKind: String, CaseIterable, Codable, Sendable {
    case terminal, browser, agent

    /// The right-column placement kind for the two tools that can reuse an existing pane.
    public var rightColumnKind: RightColumnPlacement.Kind? {
        switch self {
        case .terminal: .terminal
        case .browser: .browser
        case .agent: nil
        }
    }

    /// Terminal and browser picks leave an agent chat's dock; an agent pick stays in it.
    public var opensBesideChat: Bool { self != .agent }
}

/// A tab opened as the new tab page (#16620): one field and a kind switch,
/// with recent sessions below, until the user picks what the tab becomes.
/// An agent choice stays in the page and starts the chat; a terminal or
/// browser choice asks the App to replace the tab (`tab.open`).
public nonisolated struct AgentPaneNewTab: Codable, Sendable, Equatable {
    /// The kind selected when the page opens: the kind of the tab it was
    /// opened from, so ⌘T keeps making what the user was using.
    public var kind: AgentPaneTabKind
    /// Each kind's New chord as the menus show it (`⇧⌘I`), keyed by
    /// ``AgentPaneTabKind/rawValue``; kinds without one are left out.
    public var hotkeys: [String: String]
    /// The folder a terminal or chat opened from the page starts in.
    public var cwd: String?
    /// The machine the page runs on, for its machine chip: this Mac's name once the launch's read
    /// answered (``AgentPaneModel/localMachineDisplayName``), so the chip names it on the first
    /// frame instead of "This Mac" until the handshake. nil on another machine, whose handshake
    /// names it, or before the read answers.
    public var host: String?
    /// The newest chats a page on this Mac listed last, as JSON text (`{sessions, device}`, from
    /// `newTab.warm`): the page lists them on its first frame instead of an empty list until its
    /// own daemon connection lists them. nil on another machine or before any page listed chats.
    public var warm: String?
    /// The tab the page opened from, as the location bar shows it (its URL or
    /// folder): in the field and selected, so typing replaces it.
    public var location: String?
    /// What a new chat of this window left when its tab opened another chat (cmux#32276): the
    /// field's draft, to edit and send or delete; nothing sends it. A page takes it once
    /// (``AgentUnsentDrafts/takeLeftover(inWindow:)``); nil for none.
    public var draft: String?
    /// What the location bar suggests besides the typed text.
    public var omnibar: AgentPaneOmnibar
    /// Recent local project folders from agent history, classic sessions and git roots.
    public var projects: [String]
    /// The design to show; nil is the page's default (B).
    public var layout: AgentPaneNewTabLayout?
    /// The template (`tabs.newTabTemplate`: "minimal", "classic" or "terminal"); the settings
    /// snapshot already reads a retired value (composer, cards, default, threads, console) as
    /// "minimal", and the web page maps one to Minimal too. nil follows `layout`. The page validates it.
    public var template: String?
    /// The extension that draws over the composer (`tabs.newTabApp`, an app id with `cmux.newtab/1`);
    /// nil draws no extension. It never replaces the page; one that is missing, hidden or fails draws nothing.
    public var app: String?
    /// The New Tab clock over the composer (`tabs.newTabClock.*`); nil draws none (the default).
    public var clock: AgentPaneNewTabClock?
    /// The agent last picked.
    public var lastAgent: String?
    /// The harness and model picked last, anywhere and per folder; nil when none was.
    public var lastPicks: AgentPaneLastPicks?
    /// The home folder, so the field reads `~/path` as a folder.
    public var home: String?
    /// The project of the chat the person last picked and started (`newTab.remember` `started`):
    /// where a page with no folder of its own starts. nil on another machine or before any start.
    public var startedProject: String?
    /// The folder or GitHub repository the person last started a Cloud chat in (`newTab.remember` `cloudStarted`):
    /// where a page with Cloud picked starts (cmux#53226). nil on another machine or before any Cloud start.
    public var cloudStartedProject: String?
    /// Identifies the opening whose focused field must acknowledge readiness.
    public var inputToken: String?
    /// false: the page leaves its field unfocused (Cmd-L opened it for the omnibar, cx-e2aa);
    /// nil focuses it.
    public var focusesField: Bool?
    /// true: the page is agent history (Show Agent History, `agentHistory.show`, cx-zlnl), every chat on this
    /// device with nothing to type; nil is the New Tab page.
    public var history: Bool?
    /// true: Integrate a harness was dismissed for good (`newTab.remember` `harnessHint: "dismissed"`); nil offers it
    /// when no harness is installed.
    public var harnessHintDismissed: Bool?
    /// true: the page lists only its own connection's chats, not the store every page shares
    /// (another machine's page, ``warmedOnThisMac(_:)``); nil shares it.
    public var privateChatLists: Bool?
    /// true: the page's chats start on another machine (it opened beside an SSH or Cloud machine's tab, whose daemon
    /// is not this Mac's: ``warmedOnThisMac(_:)``); nil: on this Mac. On the first frame, before the page's own
    /// connection says so: a send that names `@computer-use` decides on that machine, never on this Mac's Computer Use
    /// Setup (review round 3 of #48024).
    public var startsRemote: Bool?
    /// false: Show All Chats on New Tab is off (`sidebar.showChats`): the page lists the recent
    /// chats only, never All chats; nil lists All chats where the template does.
    public var allChats: Bool?
    /// Where the page's new chat starts, as this Mac already knows it (``AgentPaneStartFolders/local(of:)``):
    /// the page draws its project, or Do not work in a project, on its first frame, and the handshake's
    /// answer from the store replaces it only when it differs. Set on the context the page gets
    /// (``AgentPaneModel/newTabForPage``), never on the tab's own, so it draws no other screen.
    public var start: AgentPaneNewTabStart?
    /// The chat a person's Split Right or Split Down left (``AgentChatStartPick``).
    public var startAs: AgentChatStartPick?
    /// true: parked New Tab spare (`NewTabSparePool`); `#nt-boot` stays hidden until adopted.
    public var parked: Bool?
    /// true: opened in a split pane (`NewTabPage.split`), which shows quick surface pills under the composer.
    public var isSplit: Bool?

    public init(kind: AgentPaneTabKind, hotkeys: [AgentPaneTabKind: String] = [:], cwd: String? = nil,
                location: String? = nil, omnibar: AgentPaneOmnibar = AgentPaneOmnibar(), projects: [String] = [],
                layout: AgentPaneNewTabLayout? = nil,
                lastAgent: String? = nil, lastPicks: AgentPaneLastPicks? = nil, home: String? = nil,
                template: String? = nil) {
        self.kind = kind
        self.hotkeys = Dictionary(uniqueKeysWithValues: hotkeys.map { ($0.key.rawValue, $0.value) })
        self.cwd = cwd
        self.location = location
        self.omnibar = omnibar
        // Keep the host DTO lossless. The web page owns presentation limits and
        // validation after the Codable handshake crosses the bridge.
        self.projects = projects
        self.layout = layout
        self.template = template
        self.lastAgent = lastAgent
        self.lastPicks = lastPicks
        self.home = home
        self.inputToken = nil
    }
}

extension AgentPaneNewTab {
    /// The page with `app`'s `cmux.newtab/1` over its composer (`tabs.newTabApp`); nil draws none.
    public func showingApp(_ app: String?) -> AgentPaneNewTab { var page = self; page.app = app; return page }
    /// The page with the New Tab clock over its composer (`tabs.newTabClock.*`); nil draws none.
    public func showingClock(_ clock: AgentPaneNewTabClock?) -> AgentPaneNewTab { var page = self; page.clock = clock; return page }
    /// Marks this context as a parked `NewTabSparePool` spare so `#nt-boot` stays hidden while parked.
    public func parkedSpare() -> AgentPaneNewTab { var page = self; page.parked = true; return page }

    /// The page with the clock `setting` asks for (`tabs.newTabClock.*`); nil (off, the default) draws none.
    public func showingClock(_ setting: NewTabClockSetting?) -> AgentPaneNewTab {
        showingClock(setting.map {
            AgentPaneNewTabClock(font: $0.font.rawValue, weight: $0.weight.rawValue, color: $0.color.rawValue, date: $0.date)
        })
    }

    /// The page with Integrate a harness off when it was dismissed for good.
    public func dismissingHarnessHint(_ dismissed: Bool) -> AgentPaneNewTab {
        var page = self
        page.harnessHintDismissed = dismissed ? true : nil
        return page
    }

    /// The page with the project of the chat the person last picked and started, if any.
    public func startingIn(_ startedProject: String?, cloud cloudStartedProject: String? = nil) -> AgentPaneNewTab {
        var page = self
        page.startedProject = startedProject
        page.cloudStartedProject = cloudStartedProject
        return page
    }

    /// The page with All chats left out (recent chats only) when Show All Chats on New Tab is off.
    public func listingAllChats(_ shown: Bool) -> AgentPaneNewTab {
        var page = self
        page.allChats = shown ? nil : false
        return page
    }

    /// The page with the open tabs and other workspaces of `lists` in its bar; nil keeps the page's own. A page
    /// whose view is made after its tab opened gets the lists of then. The folders stay
    /// the page's own, as at a refresh (``AgentPaneView/refreshNewTabPlaces(tabs:workspaces:)``).
    public func listing(_ lists: NewTabPlaces.Lists?) -> AgentPaneNewTab {
        guard let lists else { return self }
        var page = self
        page.omnibar.tabs = lists.tabs
        page.omnibar.workspaces = lists.workspaces
        return page
    }
}

/// The New Tab clock's look as the page reads it (`newTab.clock`, webviews newtab/NewTabClock.tsx
/// `readClockStyle`): the setting's choice values, which the page validates.
public nonisolated struct AgentPaneNewTabClock: Codable, Sendable, Equatable {
    public var font: String
    public var weight: String
    public var color: String
    public var date: Bool

    public init(font: String, weight: String, color: String, date: Bool) {
        self.font = font
        self.weight = weight
        self.color = color
        self.date = date
    }
}

extension AgentPaneNewTab {
    /// The newest chats a local page posted (`newTab.warm`), for the next page's ``warm``.
    @MainActor public internal(set) static var warmed: String?
    /// The largest `newTab.warm` the host keeps.
    nonisolated public static let maximumWarmBytes = 512 * 1024

    /// The page as it opens on this Mac (`local`): this Mac's name as its `host` once the launch's
    /// read has answered, and the newest chats a page listed as its ``warm``, so its first frame
    /// names the Mac and lists the chats. Every opening (Cmd-T, +, a new workspace, a split, an
    /// adopted spare) makes its context here, so each decides from the same snapshot.
    @MainActor public func warmedOnThisMac(_ local: Bool = true) -> AgentPaneNewTab {
        var page = self
        if local {
            page.host = AgentPaneModel.localMachineDisplayName
            page.warm = Self.warmed
        } else {
            // Another machine's page lists its own chats, never the ones this Mac's pages share
            // (webviews newtab/chatStore.ts), not even before its handshake names its origin.
            page.privateChatLists = true
            page.startsRemote = true
        }
        return page
    }
}

/// The location bar's suggestions from the app (#16651 follow-up): open tabs and
/// workspaces to jump to, folders to open a terminal in, recent commands and pages.
/// The page validates and caps each list before ranking it.
public nonisolated struct AgentPaneOmnibar: Codable, Sendable, Equatable {
    public struct Tab: Codable, Sendable, Equatable {
        public var id: String
        public var kind: AgentPaneTabKind
        public var title: String
        public var detail: String?
        public var workspace: String?
        /// A browser tab's favicon as a `data:image/png` URL (the page allows only inline images).
        public var icon: String?

        public init(id: String, kind: AgentPaneTabKind, title: String, detail: String? = nil, workspace: String? = nil,
                    icon: String? = nil) {
            self.id = id
            self.kind = kind
            self.title = title
            self.detail = detail
            self.workspace = workspace
            self.icon = icon
        }
    }

    public struct Workspace: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        public var detail: String?

        public init(id: String, name: String, detail: String? = nil) {
            self.id = id
            self.name = name
            self.detail = detail
        }
    }

    public struct Page: Codable, Sendable, Equatable {
        public var url: String
        public var title: String?
        /// The page's site favicon as a `data:image/png` URL.
        public var icon: String?

        public init(url: String, title: String? = nil, icon: String? = nil) {
            self.url = url
            self.title = title
            self.icon = icon
        }
    }

    /// A site the person visits, by host (`gmail.com`, no `www.`; with its port): its typed and plain visits and its
    /// last visit, ms since 1970. What the page's short text completes to (newtab/siteCompletion.ts). `http`: its
    /// latest visit was over http, so it opens over http (a local dev server); nil for https.
    public struct Site: Codable, Sendable, Equatable {
        public var host: String
        public var typed: Int
        public var visits: Int
        public var last: Double
        public var http: Bool?

        public init(host: String, typed: Int, visits: Int, last: Double, http: Bool? = nil) {
            self.host = host
            self.typed = typed
            self.visits = visits
            self.last = last
            self.http = http == true ? true : nil
        }

        /// The page's JSON for this site (`http` only when true).
        var reply: [String: Any] {
            var out: [String: Any] = ["host": host, "typed": typed, "visits": visits, "last": last]
            if http == true { out["http"] = true }
            return out
        }
    }

    /// The sites of `visits` (one per host, its visits already summed: the browser history's sites), most weighted
    /// first as the page weighs them (a typed visit counts 10, halving every 30 days from `now`), at most
    /// ``maximumSites``.
    public static func sites(of visits: [(host: String, http: Bool, typed: Int, visits: Int, last: Date)], now: Date) -> [Site] {
        let nowMS: Double = now.timeIntervalSince1970 * 1_000
        func weight(_ site: Site) -> Double {
            let count = Double(10 * site.typed + site.visits)
            let age: Double = max(0, nowMS - site.last)
            return count * pow(0.5, age / siteHalfLifeMS)
        }
        let weighed: [(site: Site, weight: Double)] = visits.map { visit in
            let site = Site(host: visit.host, typed: visit.typed, visits: visit.visits, last: visit.last.timeIntervalSince1970 * 1_000, http: visit.http)
            return (site: site, weight: weight(site))
        }
        let ordered = weighed.sorted { left, right in
            left.weight != right.weight ? left.weight > right.weight : left.site.host < right.site.host
        }
        return ordered.prefix(maximumSites).map(\.site)
    }

    /// Bound for ``sites``: enough for every short prefix's leader, a few kilobytes.
    public static let maximumSites = 200
    /// A visit's weight halves every 30 days (newtab/siteCompletion.ts HALF_LIFE_MS).
    static let siteHalfLifeMS: Double = 30 * 24 * 60 * 60 * 1_000

    /// A host-owned action the omnibar may invoke by id: a Commands palette (Cmd-Shift-P) row.
    public struct Action: Codable, Sendable, Equatable {
        public var id: String
        public var title: String
        /// The palette section the action sits in ("Tabs"), shown beside the title.
        public var detail: String?
        public var keywords: [String]
        /// The action's shortcut keycaps (`["⌘", "T"]`); nil without one.
        public var keycaps: [String]?
        /// The command palette's symbol name.
        public var symbol: String?

        public init(id: String, title: String, detail: String? = nil, keywords: [String] = [],
                    keycaps: [String]? = nil, symbol: String? = nil) {
            self.id = id
            self.title = title
            self.detail = detail
            self.keywords = keywords
            self.keycaps = keycaps
            self.symbol = symbol
        }
    }

    /// A browser profile the page can open an address in (Open in Profile…, Lawrence 2026-11-05).
    public struct Profile: Codable, Sendable, Equatable {
        /// `default` or the profile's UUID, as `tab.open`'s `profile` names it.
        public var id: String
        /// The name the person gave it.
        public var name: String
        /// Its color name (`blue`), nil without one.
        public var color: String?

        public init(id: String, name: String, color: String? = nil) {
            self.id = id
            self.name = name
            self.color = color
        }
    }

    /// Bound for newly introduced recent project suggestions.
    public static let maximumEntries = 40
    /// Bound for the browser profiles the page lists.
    public static let maximumProfiles = 200
    /// Bound for the action rows: every Commands palette action fits (hundreds), a runaway list does not.
    public static let maximumActions = 2000

    public var tabs: [Tab]
    public var workspaces: [Workspace]
    public var folders: [String]
    /// Recent local project folders for the agent picker. This is separate
    /// from `folders`, which is kept for terminal suggestions.
    public var projects: [String]
    public var actions: [Action]
    public var commands: [String]
    public var history: [Page]
    /// Saved browser bookmarks, newest or tree order as supplied by the host.
    public var bookmarks: [Page]
    /// The Commands palette's pick history (its `FrecencyStore`) for the rows the bar lists, by the palette's usage
    /// key (`tab:ID`, `workspace:ID`, `action:ID`): each key's decayed use count. The bar orders matches of one kind
    /// by it, so what the person picks often and lately comes first here as in the palette (cmuxterm-hq lenses
    /// slack-firefox-frecency.md). Only keys with uses; at most ``maximumUses``.
    public var uses: [String: Double]

    /// Bound for ``uses``: the most-used keys only.
    public static let maximumUses = 200

    /// This Mac's browser profiles, Default first; nil where the host opens no address in a named
    /// profile (the page then offers no profile rows).
    public var profiles: [Profile]?
    /// The sites the person visits most (``sites(of:now:)``), at most ``maximumSites``.
    public var sites: [Site]

    public init(tabs: [Tab] = [], workspaces: [Workspace] = [], folders: [String] = [], projects: [String] = [],
                actions: [Action] = [], commands: [String] = [], history: [Page] = [], bookmarks: [Page] = [], uses: [String: Double] = [:],
                profiles: [Profile]? = nil, sites: [Site] = []) {
        let cap = Self.maximumEntries
        self.tabs = tabs
        self.workspaces = workspaces
        self.folders = folders
        self.projects = Array(projects.prefix(cap))
        self.actions = Array(actions.prefix(Self.maximumActions))
        self.commands = commands
        self.history = history
        self.bookmarks = bookmarks
        self.uses = uses.count > Self.maximumUses
            ? Dictionary(uniqueKeysWithValues: uses.sorted { $0.value > $1.value }.prefix(Self.maximumUses).map { ($0.key, $0.value) })
            : uses
        self.profiles = profiles.map { Array($0.prefix(Self.maximumProfiles)) }
        self.sites = Array(sites.prefix(Self.maximumSites))
    }

    private enum CodingKeys: String, CodingKey { case tabs, workspaces, folders, projects, actions, commands, history, bookmarks, uses, profiles, sites }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            tabs: try values.decodeIfPresent([Tab].self, forKey: .tabs) ?? [],
            workspaces: try values.decodeIfPresent([Workspace].self, forKey: .workspaces) ?? [],
            folders: try values.decodeIfPresent([String].self, forKey: .folders) ?? [],
            projects: try values.decodeIfPresent([String].self, forKey: .projects) ?? [],
            actions: try values.decodeIfPresent([Action].self, forKey: .actions) ?? [],
            commands: try values.decodeIfPresent([String].self, forKey: .commands) ?? [],
            history: try values.decodeIfPresent([Page].self, forKey: .history) ?? [],
            bookmarks: try values.decodeIfPresent([Page].self, forKey: .bookmarks) ?? [],
            uses: try values.decodeIfPresent([String: Double].self, forKey: .uses) ?? [:],
            profiles: try values.decodeIfPresent([Profile].self, forKey: .profiles),
            sites: try values.decodeIfPresent([Site].self, forKey: .sites) ?? []
        )
    }

    var reply: [String: Any] {
        func optional(_ pairs: [(String, String?)]) -> [String: Any] {
            Dictionary(uniqueKeysWithValues: pairs.compactMap { key, value in value.map { (key, $0 as Any) } })
        }
        return [
            "tabs": tabs.map {
                optional([("id", $0.id), ("kind", $0.kind.rawValue), ("title", $0.title), ("detail", $0.detail),
                          ("workspace", $0.workspace), ("icon", $0.icon)])
            },
            "workspaces": workspaces.map { optional([("id", $0.id), ("name", $0.name), ("detail", $0.detail)]) },
            "folders": folders,
            "projects": projects,
            "actions": actions.map { action in
                optional([("id", action.id), ("title", action.title), ("detail", action.detail), ("symbol", action.symbol)])
                    .merging(["keywords": action.keywords]) { left, _ in left }
                    .merging(action.keycaps.map { ["keycaps": $0] } ?? [:]) { left, _ in left }
            },
            "commands": commands,
            "history": history.map { optional([("url", $0.url), ("title", $0.title), ("icon", $0.icon)]) },
            "bookmarks": bookmarks.map { optional([("url", $0.url), ("title", $0.title), ("icon", $0.icon)]) },
            "uses": uses,
            "sites": sites.map(\.reply),
        ].merging(profiles.map { ["profiles": $0.map { optional([("id", $0.id), ("name", $0.name), ("color", $0.color)]) }] } ?? [:]) { left, _ in left }
    }
}

/// A new chat's start folder before the store's answer (``AgentPaneNewTab/start``): the folder, or
/// none with Choose Folder… offered (the workspace's agent-home folder).
public nonisolated struct AgentPaneNewTabStart: Codable, Sendable, Equatable {
    public var cwd: String?
    public var chooseFolder: Bool?

    public init(cwd: String? = nil, chooseFolder: Bool? = nil) {
        self.cwd = cwd
        self.chooseFolder = chooseFolder
    }
}
