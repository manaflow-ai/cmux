public import Foundation

/// Which new tab design the page shows (Debug Settings `newTab.layout`):
/// `b` the Search | Ask screen, `a` the Terminal | Browser | Agent page,
/// kept until B passes dogfood (plans/cmux-next/new-tab.md, decision Q6).
public nonisolated enum AgentPaneNewTabLayout: String, CaseIterable, Codable, Sendable {
    case a, b
}

/// What the page asks the App to replace it with (`tab.open`).
public nonisolated struct AgentPaneOpenTab: Equatable, Sendable {
    public var kind: AgentPaneTabKind
    public var text: String
    /// A terminal's folder when the page picked one.
    public var cwd: String?
    /// Browser: search `text` with the search engine even when it reads as an address.
    public var search: Bool
    /// Terminal: run `text` (variant A's Enter) or only type it at the prompt (`!`).
    public var run: Bool
    /// The page stays open beside the new tab (the Harnesses page's Sign In and Install…).
    public var keep: Bool
    /// Browser: the profile the page's Open in Profile… or Open in New Profile row named; nil opens
    /// in the profile a new tab of the workspace gets.
    public var profile: AgentPaneOpenTabProfile?
    /// The page's New terminal and New browser tab buttons: the new tab takes the page's place in its
    /// pane, never the pane on the right or a new split (`newTab.picksFollowLinks` is for picks).
    public var inPlace: Bool
    /// Browser: the person asked for a new tab (Option-Return or a modified row click, as in Chrome's
    /// omnibox), so the address opens where links go and the page stays. Without it a browser pick is a
    /// navigation: it takes the page's tab (``navigatesInPlace``).
    /// Terminal: a setup command explicitly requested alongside its source.
    public var beside: Bool

    public var splitsForSetup: Bool { kind == .terminal && keep && run && beside && cloudTerminal == nil }

    static func opensBeside(_ kind: AgentPaneTabKind, params: [String: Any]?) -> Bool {
        guard params?["beside"] as? Bool == true else { return false }
        return kind == .browser || (kind == .terminal && params?["keep"] as? Bool == true && params?["run"] as? Bool == true)
    }
    /// Typed in the page's own field (its Terminal or Browser pick), not one of its setup actions (Sign In, Install, Log
    /// In): only these follow a Cloud chat the page was opened from to its machine (cmux#57249).
    public var picked: Bool
    /// Browser: the machine whose localhost the tab reaches through a proxy on this Mac (a Cloud v2 chat's Cloud
    /// browser, ``AgentPaneOpenTabMachine``); nil for every other open.
    public var machine: AgentPaneOpenTabMachine?
    /// Terminal: the name of the Cloud machine whose shell `text` opens (a Cloud v2 chat's Terminal); the tab wears
    /// the cloud, as a Cloud machine's own terminal does. Nil for every other open.
    public var cloudTerminal: String?
    /// Echoed only by a Cloud tool opened through a native header request.
    public var cloudToolRequestID: UUID?
    /// Terminal: the program and arguments that open that machine's shell (`machine.argv`, the Cloud v2 bridge's
    /// `terminalArgv`). The tab starts on it instead of a shell of this Mac that `text` is typed into, so no launch
    /// line shows on the screen or as the tab's name, and the tab ends with the machine's shell. Nil when the page
    /// names none (an older bridge): `text` is typed, as before.
    public var cloudProgram: [String]?

    public init(kind: AgentPaneTabKind, text: String, cwd: String? = nil, search: Bool = false, run: Bool = true, keep: Bool = false,
                profile: AgentPaneOpenTabProfile? = nil, inPlace: Bool = false, picked: Bool = false, beside: Bool = false) {
        self.picked = picked
        self.profile = profile
        self.inPlace = inPlace
        self.beside = beside
        self.kind = kind
        self.text = text
        self.cwd = cwd
        self.search = search
        self.run = run
        self.keep = keep
    }

    /// The browser proxy has already been validated. Only a machine tool can answer a header command.
    mutating func readCloudTool(params: [String: Any]?) {
        if kind == .terminal {
            cloudTerminal = AgentPaneOpenTabMachine.terminalName(params: params)
            cloudProgram = AgentPaneOpenTabMachine.terminalProgram(params: params)
        }
        if machine != nil || cloudTerminal != nil {
            cloudToolRequestID = (params?["cloudToolRequestID"] as? String).flatMap(UUID.init(uuidString:))
        }
    }

    /// Whether this open navigates the page's own tab: a browser pick (a typed address, a web search, a
    /// visited page, a profile pick) that asked for no new tab, as Return in a browser's new tab loads there
    /// (Lawrence 2026-11-11: "we should instead just open it as replacement of current page, so a
    /// navigation"). `newTab.picksFollowLinks` still sends terminals and chats where links go.
    public var navigatesInPlace: Bool { kind == .browser && !beside && !keep }

    /// Whether this pick, on a page beside a lone chat, docks the chat left so the pick's pane is the column on its
    /// right (main pane layout): a terminal, or a browser asked for in a new tab. A navigation docks nothing: the
    /// address loads in the page's tab beside the chat's, as a lone chat's New Browser Tab stays a tab in its pane
    /// (#49625; Lucas 2026-12-05: "it opens as a split to my 1st tab"). Nor do the create buttons or a setup action.
    public var docksLoneChat: Bool { !keep && !inPlace && !navigatesInPlace }
}
