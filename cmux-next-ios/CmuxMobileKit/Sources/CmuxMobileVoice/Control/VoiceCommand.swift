import Foundation

/// Everything voice can do: the hard allowlist.
///
/// Every case moves around, opens, shows or scrolls. Nothing here closes a workspace or tab, deletes,
/// sends, stops an agent, approves, signs out or changes a setting, and ``VoiceNavigating`` takes only
/// these values, so no transcript can reach such an action whatever a recognizer hears. Adding a case is
/// adding to what an open microphone may do: `VoiceAllowlistTests` pins the list, so it changes in review.
public enum VoiceCommand: String, CaseIterable, Sendable {
    // The app's tabs and lists.
    case showChief, showWorkspaces, showFeed, showSettings
    case searchWorkspaces, showNewTask
    case showTeams, hideTeams, switchTeam
    case filterMac, showAllMacs
    case openChief, chiefInfo, chatColors, newMessage
    case filterFeed
    // Workspaces and their tabs.
    case openWorkspace, openTab, openTabElsewhere
    case nextTab, previousTab, tabNumber, lastTab
    case newTab, newTabOfKind
    case showTabGrid, hideTabGrid, searchTabs, showAgentChats
    case showChat, showTerminal, showWorkingAgent, latestUnread, lastPrompt
    // Panels of the page on screen.
    case chatChanges, chatSession, chatSubagents, chatCheckpoints, chatEvents, chatReplay, chatFiles, chatFind, chatTurns
    case chatDisplay, chatStatus, chatCopy, openSubagent
    case terminalFind, terminalFiles, connectedDevices
    case nextMatch, previousMatch, nextTurn, previousTurn
    case browserBack, browserForward, browserFind
    // Settings: opens the page at the row; the person changes it by hand.
    case openSetting, changeSetting
    // Scrolling and leaving.
    case scrollTop, scrollBottom, scrollMiddle, scrollUp, scrollDown
    case scrollToSetting, scrollToWorkspace, scrollToText
    case goBack, hideSheet
    // Voice itself.
    case showHelp, pick, cancel, end

    /// What asks for it (`cmux-voice-command`'s phrase syntax: `(a|b)`, `[optional]`, `{slot}`).
    var phrases: [String] {
        switch self {
        case .showChief: ["(show|open|go to|switch to) (chief|home) [tab]", "(chief|home)", "go home"]
        case .showWorkspaces: ["(show|open|go to|switch to) [all] workspaces [tab|list]", "workspaces"]
        case .showFeed: ["(show|open|go to|switch to) feed [tab]", "feed"]
        case .showSettings: ["(show|open|go to|switch to) settings [tab|page]", "settings"]
        case .searchWorkspaces: ["(search|find) [a] (workspaces|workspace)", "(open|show) [workspace] search"]
        case .showNewTask: ["(open|show|start|new) [new] task [composer]"]
        case .showTeams: ["(show|open) (teams|sidebar|side bar|team sidebar|menu)"]
        case .hideTeams: ["(hide|close) (teams|sidebar|side bar|team sidebar|menu)"]
        case .switchTeam: ["(switch to|open|show|go to) [team] {team} team", "(switch to|open|go to) team {team}", "switch team to {team}"]
        case .filterMac: ["(show|filter) [only] [workspaces] (on|by|from) {mac}", "show only {mac}"]
        case .showAllMacs: ["show all (macs|computers)", "show workspaces (on|from) all macs"]
        case .openChief: ["(open|show|go to|switch to) {chief} [chief|conversation]"]
        case .chiefInfo: ["(show|open|go to) (chief|conversation) (info|details|information)"]
        case .chatColors: ["(show|open|go to) [chat] (colors|colours)"]
        case .newMessage: ["[open|start|show] new message"]
        case .filterFeed: ["(show|filter) [only] {feedfilter} [in] [feed]", "filter [feed] (by|to) {feedfilter}"]
        case .openWorkspace: ["(open|show|go to|switch to) [workspace] {workspace} [workspace]"]
        case .openTab: ["(open|show|go to|switch to) [tab] {tab} [tab|agent|chat]"]
        case .openTabElsewhere:
            ["(open|show|go to|switch to) {othertab} [tab|agent|chat]", "(open|show|go to|switch to) {othertab} [tab] in {workspace}"]
        case .nextTab: ["[go to|show|open|switch to] next tab", "tab right"]
        case .previousTab: ["[go to|show|open|switch to] (previous|last used) tab", "tab left"]
        case .tabNumber: ["(open|show|go to|switch to) tab [number] {number}", "(open|show|go to|switch to) {number} tab", "tab {number}"]
        case .lastTab: ["[open|show|go to|switch to] last tab"]
        case .newTab: ["(open|start|make|create|new) [new] tab"]
        case .newTabOfKind: ["(open|start|make|create) new {kind} [tab|chat|session]", "new {kind} [tab|chat|session]",
                             "(open|start|make|create) new tab with {kind}"]
        case .showTabGrid: ["(show|open) [all] [open] (tabs|tab grid|tab overview|grid|overview)"]
        case .hideTabGrid: ["(hide|close|leave) (tab grid|tab overview|grid|overview)", "hide tabs"]
        case .searchTabs: ["(search|find) [in] [all] tabs", "(open|show) tab search"]
        case .showAgentChats: ["(show|open|go to|search) [all] agent chats", "(show|open) chat history"]
        case .showChat: ["(show|open|go to|switch to) chat [view|face]"]
        case .showTerminal: ["(show|open|go to|switch to) terminal [view|face]"]
        case .showWorkingAgent:
            ["show [what] [is] (working|running) [agent]", "(show|open|go to) (working|running|busy) agent", "show live agent"]
        case .latestUnread: ["(show|open|go to|jump to) [latest|newest|next] (unread|notification)", "what needs attention"]
        case .lastPrompt: ["(show|open|go to|jump to) last prompt"]
        case .chatChanges: ["(show|open|go to) [all] (changes|edits|diff|agent edits)"]
        case .chatSession: ["(show|open|go to) session (info|details|information)"]
        case .chatSubagents: ["(show|open|go to) (subagents|sub agents)"]
        case .chatCheckpoints: ["(show|open|go to) (checkpoints|check points)"]
        case .chatEvents: ["(show|open|go to) (events|event inspector)"]
        case .chatReplay: ["(show|open|go to) (replay|conversation replay)"]
        case .chatFiles: ["(show|open|go to) (files|artifacts|chat files)"]
        case .chatFind: ["(find|search) in [this] (chat|conversation)", "(open|show) find in chat", "search chat"]
        case .chatTurns: ["(show|open|go to) (turns|prompts|turn navigator)", "jump to turn"]
        case .chatDisplay: ["(show|open|go to) (display settings|text size|text width|text and width)"]
        case .chatStatus: ["(show|open|go to) [session|agent|chat] status"]
        case .chatCopy: ["(show|open) copy [choices|options|menu]"]
        case .openSubagent: ["(show|open|go to) [subagent|sub agent] {subagent} [subagent|sub agent]"]
        case .connectedDevices: ["(show|open|go to) (connected|terminal) devices"]
        case .nextMatch: ["[go to|show] next (match|result)", "find next"]
        case .previousMatch: ["[go to|show] previous (match|result)", "find previous"]
        case .nextTurn: ["[go to|jump to|show] next (turn|prompt)"]
        case .previousTurn: ["[go to|jump to|show] previous (turn|prompt)"]
        case .browserFind: ["(find|search) (in|on) [this] (page|web page|browser)", "(open|show) find in page"]
        case .terminalFind: ["(find|search) in terminal", "(open|show) (find|search) in terminal", "search terminal"]
        case .terminalFiles: ["(show|open|go to) (links|files and links)"]
        case .browserBack: ["(browser|page|web) back", "(back|go back) [one|a] (page|web page)", "go back in browser"]
        case .browserForward: ["(browser|page|web) forward", "[go] forward [one|a] [page]", "go forward in browser"]
        case .openSetting:
            ["(open|show|go to|find) {setting} [settings|setting|page]", "(open|show|go to) settings [for|to] {setting}", "{setting} settings"]
        case .changeSetting: ["(turn on|switch on|turn up|adjust|increase|decrease|configure|toggle) {setting} [setting|settings]"]
        case .scrollTop: ["(scroll|go|jump) [all way] [back] [up] to [very] (top|beginning|start)", "(top|scroll top)"]
        case .scrollBottom: ["(scroll|go|jump) [all way] [down] to [very] (bottom|end|newest|latest)", "(bottom|scroll bottom)"]
        case .scrollMiddle: ["(scroll|go|jump) to (middle|half way|halfway)", "scroll half way"]
        case .scrollUp: ["scroll up [bit|little|page|more|one page]", "(page up|scroll back|up)"]
        case .scrollDown: ["scroll [down] [bit|little|page|more|one page]", "(page down|down|keep scrolling)"]
        case .scrollToSetting: ["(scroll|jump) [down|up] to {setting} [setting]"]
        case .scrollToWorkspace: ["(scroll|jump) [down|up] to {workspace} [workspace]"]
        case .scrollToText: ["(scroll|jump) [down|up] to {text}"]
        case .goBack: ["(go back|back|take back)", "go back [to] [previous] [screen]", "go back to previous page"]
        case .hideSheet: ["(hide|close) sheet", "done"]
        case .showHelp: ["help", "(show|open) (help|commands|voice commands)", "what can (i say|you do)"]
        case .pick: ["[open|show|pick|choose|go to] {number} [one|option]", "[option|number] {number}", "[open|pick|choose] {choice}"]
        case .cancel: ["(cancel|stop|never mind|nevermind)"]
        case .end: ["(stop|end|exit|quit|close) (listening|voice|voice mode|voice control)", "turn off voice", "(goodbye|hang up)"]
        }
    }

    /// Settles a near tie: a more exact thing to ask for wins over a name that sounds like it.
    var priority: Int {
        switch self {
        case .pick, .end, .cancel: 9
        case .openTab, .scrollToSetting: 2
        case .openTabElsewhere, .openChief, .openSubagent: -1
        case .openWorkspace: 1
        case .openSetting, .changeSetting, .scrollToWorkspace, .filterFeed: 0
        case .scrollToText: -2
        default: 5
        }
    }

    /// What it names; nil when it stands alone.
    var slots: [VoiceSlot] {
        switch self {
        case .switchTeam: [.team]
        case .filterMac: [.mac]
        case .openChief: [.chief]
        case .openWorkspace, .scrollToWorkspace: [.workspace]
        case .openTab: [.tab]
        case .openTabElsewhere: [.othertab]
        case .newTabOfKind: [.kind]
        case .openSubagent: [.subagent]
        case .filterFeed: [.feedfilter]
        case .openSetting, .changeSetting, .scrollToSetting: [.setting]
        default: []
        }
    }
}

/// The kinds of thing a command can name.
public enum VoiceSlot: String, CaseIterable, Sendable {
    case workspace, tab, othertab, kind, setting, team, mac, chief, subagent, feedfilter, choice
}

/// One thing a command can name, as it is written on screen.
public struct VoiceNamed: Hashable, Sendable, Encodable {
    public var id: String
    public var name: String
    /// Other words for it.
    public var aliases: [String]
    /// Where it is ("cmux, MacBook Pro"), to tell two of one name apart; shown, never matched.
    public var detail: String?

    public init(id: String, name: String, aliases: [String] = [], detail: String? = nil) {
        self.id = id
        self.name = name
        self.aliases = aliases
        self.detail = detail
    }

    private enum CodingKeys: String, CodingKey { case id, name, aliases }
}

/// What the screen offers voice now.
public struct VoiceOffers: Sendable {
    public var commands: Set<VoiceCommand>
    public var named: [VoiceSlot: [VoiceNamed]]

    public init(commands: Set<VoiceCommand>, named: [VoiceSlot: [VoiceNamed]] = [:]) {
        self.commands = commands
        self.named = named
    }
}

/// One understood command with what it names.
public struct VoiceRequest: Hashable, Sendable {
    public var command: VoiceCommand
    public var target: VoiceNamed?
    /// ``VoiceCommand/openTabElsewhere``'s "in {workspace}".
    public var workspace: VoiceNamed?
    public var number: Int?
    public var text: String?

    public init(_ command: VoiceCommand, target: VoiceNamed? = nil, workspace: VoiceNamed? = nil, number: Int? = nil, text: String? = nil) {
        self.command = command
        self.target = target
        self.workspace = workspace
        self.number = number
        self.text = text
    }
}
