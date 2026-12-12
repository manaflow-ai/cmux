public import Foundation

/// The classic import prompt's words (table `ImportSuggestions`), in plain sentences (Leo 2026-11-15, on the
/// label-and-number list it replaced: "this is kinda strange. what happened here?") for one classic save: what comes
/// over and when classic saved it, what opening it does, then only the cautions that apply. A count of zero never shows.
public nonisolated struct ClassicImportPreviewStrings: Equatable, Sendable {
    /// What one classic save brings, as the daemon previewed it.
    public var workspaces, browserTabs, filePages, sshWorkspaces, agentChats, skippedCloudVMs, cleanup: Int

    public init(workspaces: Int, browserTabs: Int = 0, filePages: Int = 0, sshWorkspaces: Int = 0, agentChats: Int = 0,
                skippedCloudVMs: Int = 0, cleanup: Int = 0) {
        self.workspaces = workspaces
        self.browserTabs = browserTabs
        self.filePages = filePages
        self.sshWorkspaces = sshWorkspaces
        self.agentChats = agentChats
        self.skippedCloudVMs = skippedCloudVMs
        self.cleanup = cleanup
    }

    public static var consentTitle: String {
        String(localized: "classicImport.preview.consentTitle", defaultValue: "Import from classic cmux?",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The consent prompt's rows: what an import brings, before any classic file is read (so no counts yet).
    public static var rowWorkspaces: String {
        String(localized: "classicImport.preview.rowWorkspaces", defaultValue: "Workspaces, with their splits and tabs",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var rowTerminals: String {
        String(localized: "classicImport.preview.rowTerminals", defaultValue: "Terminals in their folders, with their scrollback",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var rowAgents: String {
        String(localized: "classicImport.preview.rowAgents", defaultValue: "Agent sessions, resumed in their terminals",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var rowPages: String {
        String(localized: "classicImport.preview.rowPages", defaultValue: "Browser tabs and SSH hosts",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var rowSettings: String {
        String(localized: "classicImport.preview.rowSettings", defaultValue: "Settings, shortcuts and palette history",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The reassurance under the rows: importing reads classic, never changes it.
    public static var untouched: String {
        String(localized: "classicImport.preview.untouched", defaultValue: "Classic cmux stays as it is.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var title: String {
        String(localized: "classicImport.preview.title", defaultValue: "Import your classic cmux workspaces?", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var importButton: String {
        String(localized: "classicImport.preview.button", defaultValue: "Import", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The launch's Cancel: its prompt says where the import waits (``later``).
    public static var notNow: String {
        String(localized: "classicImport.preview.notNow", defaultValue: "Not Now", table: "ImportSuggestions", bundle: .localizedModule)
    }

    /// One row of what a save brings: its words and its SF Symbol.
    public struct Row: Equatable, Sendable {
        public var title: String
        public var symbol: String
    }

    /// The consent prompt's rows, before any classic file is read.
    public static var consentRows: [Row] {
        [Row(title: rowWorkspaces, symbol: "square.grid.2x2"), Row(title: rowTerminals, symbol: "terminal"),
         Row(title: rowAgents, symbol: "arrow.clockwise"), Row(title: rowPages, symbol: "globe"),
         Row(title: rowSettings, symbol: "gearshape")]
    }

    /// What this save brings, one row a kind, a count of zero never shown (workspaces always: a run may only
    /// replace interrupted ones).
    public var rows: [Row] {
        typealias S = Self
        return [Row(title: S.workspaces(workspaces), symbol: "square.grid.2x2")]
            + (agentChats > 0 ? [Row(title: S.agentSessions(agentChats), symbol: "arrow.clockwise")] : [])
            + (browserTabs + filePages > 0 ? [Row(title: S.browserTabs(browserTabs + filePages), symbol: "globe")] : [])
            + (sshWorkspaces > 0 ? [Row(title: S.sshWorkspaces(sshWorkspaces), symbol: "network")] : [])
    }

    /// The line over the rows: where and when classic saved them.
    public func saved(app: String, savedAt: Date, classicRunning: Bool) -> String {
        let format = classicRunning
            ? String(localized: "classicImport.preview.savedFromAutosaved", defaultValue: "From %1$@, autosaved %2$@.", table: "ImportSuggestions", bundle: .localizedModule)
            : String(localized: "classicImport.preview.savedFrom", defaultValue: "From %1$@, saved %2$@.", table: "ImportSuggestions", bundle: .localizedModule)
        return String(format: format, app, Self.savedWhen(savedAt))
    }

    /// The notes under the rows: only the cautions that apply, then that classic is left as it is, and at launch
    /// where the import waits.
    public func notes(app: String, classicRunning: Bool, atLaunch: Bool) -> [String] {
        typealias S = Self
        var notes: [String] = []
        if classicRunning { notes.append(String(format: S.stillOpen, app)) }
        if skippedCloudVMs > 0 { notes.append(S.cloudVMsSkipped(skippedCloudVMs)) }
        if cleanup > 0 { notes.append(S.interruptedClose(cleanup)) }
        return notes + [S.reassurance(atLaunch: atLaunch)]
    }

    /// "Classic cmux stays as it is." and, at launch, where the import waits, as one line.
    public static func reassurance(atLaunch: Bool) -> String {
        atLaunch ? untouched + " " + later : untouched
    }

    /// "today at 1:47 PM", "yesterday at 9:05 AM", else "Nov 3, 2026 at 1:47 PM", inside a sentence.
    public static func savedWhen(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        formatter.formattingContext = .middleOfSentence
        return formatter.string(from: date)
    }

    public static func workspaces(_ count: Int) -> String {
        String(localized: "classicImport.preview.workspaces", defaultValue: "\(count) workspaces", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func browserTabs(_ count: Int) -> String {
        String(localized: "classicImport.preview.browserTabs", defaultValue: "\(count) browser tabs", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func filePages(_ count: Int) -> String {
        String(localized: "classicImport.preview.filePages", defaultValue: "\(count) file pages", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func sshWorkspaces(_ count: Int) -> String {
        String(localized: "classicImport.preview.sshWorkspaces", defaultValue: "\(count) SSH workspaces", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func agentChats(_ count: Int) -> String {
        String(localized: "classicImport.preview.agentChats", defaultValue: "\(count) agent chats", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func cloudVMsSkipped(_ count: Int) -> String {
        String(localized: "classicImport.preview.cloudVMsSkipped", defaultValue: "\(count) Cloud VM workspaces stay in classic cmux.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func interruptedClose(_ count: Int) -> String {
        String(localized: "classicImport.preview.interruptedClose",
               defaultValue: "\(count) workspaces left by an interrupted import close first, and their terminals end.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var opensAsSaved: String {
        String(localized: "classicImport.preview.opensAsSaved", defaultValue: "They open exactly as classic saved them.", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// "They open exactly as classic saved them: pages load, SSH hosts connect and agent chats resume."
    public static var opensAsSavedDoing: String {
        String(localized: "classicImport.preview.opensAsSavedDoing", defaultValue: "They open exactly as classic saved them: %@.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var pagesLoad: String {
        String(localized: "classicImport.preview.pagesLoad", defaultValue: "pages load", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var hostsConnect: String {
        String(localized: "classicImport.preview.hostsConnect", defaultValue: "SSH hosts connect", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var chatsResume: String {
        String(localized: "classicImport.preview.chatsResume", defaultValue: "agent chats resume", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var stillOpen: String {
        String(localized: "classicImport.preview.stillOpen",
               defaultValue: "%@ is still open, so this is its last autosave. Quit it first to bring its latest state.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var later: String {
        String(localized: "classicImport.preview.later", defaultValue: "You can import them later from Settings › Import.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }

    /// The toast after the launch's Not Now: one short line, and ``importAgain`` asks again (Leo 2026-11-15, on
    /// the two-sentence toast with Don't Show Again it replaced: "the styling for that + this is just kinda awkward").
    public static var notImported: String {
        String(localized: "classicImport.toast.notImported", defaultValue: "Classic workspaces weren’t imported.", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var importAgain: String {
        String(localized: "classicImport.toast.importAgain", defaultValue: "Import…", table: "ImportSuggestions", bundle: .localizedModule)
    }

    /// The classic app that saves under `bundle` (a classic bundle id), as its Dock names it.
    public static func appName(_ bundle: String) -> String {
        let channel = { (name: String) in bundle == name || bundle.hasPrefix(name + ".") }
        if bundle == "com.cmuxterm.app" { return "cmux" }
        if channel("com.cmuxterm.app.nightly") { return "cmux NIGHTLY" }
        if channel("com.cmuxterm.app.rc") { return "cmux RC" }
        if channel("com.cmuxterm.app.staging") { return "cmux STAGING" }
        return "cmux DEV"
    }
}
