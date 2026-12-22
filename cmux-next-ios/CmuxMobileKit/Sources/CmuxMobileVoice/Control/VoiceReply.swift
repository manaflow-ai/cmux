import Foundation

/// What the bar says a command did, or why it did nothing (Resources/Localizable.xcstrings).
// lint:allow namespace: the module's string table; each member is a catalog lookup with no owning type.
public enum VoiceReply {
    public static var chief: String { String(localized: "voiceControl.reply.chief", defaultValue: "Chief", bundle: .module) }
    public static var workspaces: String { String(localized: "voiceControl.reply.workspaces", defaultValue: "Workspaces", bundle: .module) }
    public static var feed: String { String(localized: "voiceControl.reply.feed", defaultValue: "Feed", bundle: .module) }
    public static var settings: String { String(localized: "voiceControl.reply.settings", defaultValue: "Settings", bundle: .module) }
    public static var search: String { String(localized: "voiceControl.reply.search", defaultValue: "Search", bundle: .module) }
    public static var newTask: String { String(localized: "voiceControl.reply.newTask", defaultValue: "New task", bundle: .module) }
    public static var teams: String { String(localized: "voiceControl.reply.teams", defaultValue: "Teams", bundle: .module) }
    public static var allMacs: String { String(localized: "voiceControl.reply.allMacs", defaultValue: "All Macs", bundle: .module) }
    public static var info: String { String(localized: "voiceControl.reply.info", defaultValue: "Info", bundle: .module) }
    public static var tabs: String { String(localized: "voiceControl.reply.tabs", defaultValue: "Tabs", bundle: .module) }
    public static var chat: String { String(localized: "voiceControl.reply.chat", defaultValue: "Chat", bundle: .module) }
    public static var terminal: String { String(localized: "voiceControl.reply.terminal", defaultValue: "Terminal", bundle: .module) }
    public static var changes: String { String(localized: "voiceControl.reply.changes", defaultValue: "Changes", bundle: .module) }
    public static var subagents: String { String(localized: "voiceControl.reply.subagents", defaultValue: "Subagents", bundle: .module) }
    public static var checkpoints: String { String(localized: "voiceControl.reply.checkpoints", defaultValue: "Checkpoints", bundle: .module) }
    public static var events: String { String(localized: "voiceControl.reply.events", defaultValue: "Events", bundle: .module) }
    public static var replay: String { String(localized: "voiceControl.reply.replay", defaultValue: "Replay", bundle: .module) }
    public static var files: String { String(localized: "voiceControl.reply.files", defaultValue: "Files", bundle: .module) }
    public static var turns: String { String(localized: "voiceControl.reply.turns", defaultValue: "Turns", bundle: .module) }
    public static var display: String { String(localized: "voiceControl.reply.display", defaultValue: "Text and width", bundle: .module) }
    public static var agentChats: String { String(localized: "voiceControl.reply.agentChats", defaultValue: "Agent chats", bundle: .module) }
    public static var status: String { String(localized: "voiceControl.reply.status", defaultValue: "Status", bundle: .module) }
    public static var copy: String { String(localized: "voiceControl.reply.copy", defaultValue: "Copy", bundle: .module) }
    public static var devices: String { String(localized: "voiceControl.reply.devices", defaultValue: "Connected devices", bundle: .module) }
    public static var match: String { String(localized: "voiceControl.reply.match", defaultValue: "Match", bundle: .module) }
    public static var turn: String { String(localized: "voiceControl.reply.turn", defaultValue: "Turn", bundle: .module) }
    public static var colors: String { String(localized: "voiceControl.reply.colors", defaultValue: "Chat colors", bundle: .module) }
    public static var newMessage: String { String(localized: "voiceControl.reply.newMessage", defaultValue: "New message", bundle: .module) }
    public static var page: String { String(localized: "voiceControl.reply.page", defaultValue: "Page", bundle: .module) }
    public static var top: String { String(localized: "voiceControl.reply.top", defaultValue: "Top", bundle: .module) }
    public static var bottom: String { String(localized: "voiceControl.reply.bottom", defaultValue: "Bottom", bundle: .module) }
    public static var middle: String { String(localized: "voiceControl.reply.middle", defaultValue: "Middle", bundle: .module) }
    public static var up: String { String(localized: "voiceControl.reply.up", defaultValue: "Scrolled up", bundle: .module) }
    public static var down: String { String(localized: "voiceControl.reply.down", defaultValue: "Scrolled down", bundle: .module) }
    public static var back: String { String(localized: "voiceControl.reply.back", defaultValue: "Back", bundle: .module) }
    public static var closed: String { String(localized: "voiceControl.reply.closed", defaultValue: "Hidden", bundle: .module) }
    public static func newTab(_ kind: String) -> String {
        String(format: String(localized: "voiceControl.reply.newTab", defaultValue: "New tab: %@", bundle: .module), kind)
    }
    public static func found(_ words: String) -> String {
        String(format: String(localized: "voiceControl.reply.found", defaultValue: "Finding “%@”", bundle: .module), words)
    }
    /// A setting voice was asked to change: it only opens it.
    public static func tapToChange(_ setting: String) -> String {
        String(format: String(localized: "voiceControl.reply.tapToChange", defaultValue: "%@: tap to change it", bundle: .module), setting)
    }

    // Why nothing happened.
    public static var notNow: String { String(localized: "voiceControl.not.now", defaultValue: "Not right now", bundle: .module) }
    public static var notHere: String { String(localized: "voiceControl.not.here", defaultValue: "Not available here", bundle: .module) }
    public static var locked: String { String(localized: "voiceControl.not.locked", defaultValue: "Unlock cmux first", bundle: .module) }
    public static var question: String { String(localized: "voiceControl.not.question", defaultValue: "Answer the question on screen first", bundle: .module) }
    public static var draft: String { String(localized: "voiceControl.not.draft", defaultValue: "Finish or close what you’re writing first", bundle: .module) }
    public static var openWorkspaceFirst: String { String(localized: "voiceControl.not.workspace", defaultValue: "Open a workspace first", bundle: .module) }
    public static var openChatFirst: String { String(localized: "voiceControl.not.chat", defaultValue: "Open an agent chat first", bundle: .module) }
    public static var nothingThere: String { String(localized: "voiceControl.not.nothing", defaultValue: "Nothing to show there", bundle: .module) }
    public static var noSuchTab: String { String(localized: "voiceControl.not.tab", defaultValue: "No such tab", bundle: .module) }
    public static var noNewTab: String { String(localized: "voiceControl.not.newTab", defaultValue: "This Mac can’t open that now", bundle: .module) }
    public static var noneWorking: String { String(localized: "voiceControl.not.working", defaultValue: "No agent is working", bundle: .module) }
    public static var noUnread: String { String(localized: "voiceControl.not.unread", defaultValue: "Nothing unread", bundle: .module) }
    public static var noPrompt: String { String(localized: "voiceControl.not.prompt", defaultValue: "No recent prompt", bundle: .module) }
    public static var findFirst: String { String(localized: "voiceControl.not.find", defaultValue: "Find something first", bundle: .module) }
    public static var openPageFirst: String { String(localized: "voiceControl.not.browser", defaultValue: "Open a web page first", bundle: .module) }
    public static var noPage: String { String(localized: "voiceControl.not.page", defaultValue: "No page that way", bundle: .module) }
    public static var noSheet: String { String(localized: "voiceControl.not.sheet", defaultValue: "Nothing to put away", bundle: .module) }
    public static var noBack: String { String(localized: "voiceControl.not.back", defaultValue: "Nothing to go back to", bundle: .module) }
    public static var atEnd: String { String(localized: "voiceControl.not.further", defaultValue: "That’s as far as it goes", bundle: .module) }
    public static var nothingToScroll: String { String(localized: "voiceControl.not.scroll", defaultValue: "Nothing to scroll", bundle: .module) }
    public static func notFound(_ words: String) -> String {
        String(format: String(localized: "voiceControl.not.found", defaultValue: "Couldn’t find “%@”", bundle: .module), words)
    }
}
