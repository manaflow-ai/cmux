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
    public static var consentData: String {
        String(localized: "classicImport.preview.consentData", defaultValue: "Bring your workspaces, terminals, pages, SSH hosts and agent sessions.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var settingsOnly: String {
        String(localized: "classicImport.preview.settingsOnly", defaultValue: "Settings Only",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var consentEffects: String {
        String(localized: "classicImport.preview.consentEffects", defaultValue: "Add missing settings like your theme, shortcuts and text size. Keep your current choices.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var title: String {
        String(localized: "classicImport.preview.title", defaultValue: "Import your classic cmux workspaces?", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The detailed preview title. Putting the count in the headline makes the scope of the operation scannable
    /// before the person reads the supporting sentences. Localized format arguments keep this grammatical in each
    /// language that provides the key, while the existing generic title remains the consent prompt.
    public static func countTitle(_ count: Int) -> String {
        let format = String(localized: "classicImport.preview.countTitle",
                            defaultValue: "Import %lld workspaces from classic cmux?",
                            table: "ImportSuggestions", bundle: .localizedModule)
        return String(format: format, locale: Locale.current, Int64(count))
    }
    public static var importButton: String {
        String(localized: "classicImport.preview.button", defaultValue: "Import", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The prompt's Cancel: the import waits, and the toast after it offers Import….
    public static var notNow: String {
        String(localized: "classicImport.preview.notNow", defaultValue: "Not Now", table: "ImportSuggestions", bundle: .localizedModule)
    }

    /// The prompt's lines for this save of classic app `app` (as its Dock names it).
    public func lines(app: String, savedAt: Date, classicRunning: Bool) -> [String] {
        typealias S = Self
        let effects = (browserTabs + filePages > 0 ? [S.pagesLoad] : [])
            + (sshWorkspaces > 0 ? [S.hostsConnect] : []) + (agentChats > 0 ? [S.chatsResume] : [])
        var lines = [summary(app: app, savedAt: savedAt, classicRunning: classicRunning),
                     effects.isEmpty ? S.opensAsSaved : String(format: S.opensAsSavedDoing, ListFormatter.localizedString(byJoining: effects))]
        if classicRunning { lines.append(String(format: S.stillOpen, app)) }
        if skippedCloudVMs > 0 { lines.append(S.cloudVMsSkipped(skippedCloudVMs)) }
        if cleanup > 0 { lines.append(S.interruptedClose(cleanup)) }
        return lines
    }

    /// "8 workspaces, 2 browser tabs and 1 agent chat from cmux, saved today at 1:47 PM." Workspaces always (a
    /// run may only replace interrupted ones); the rest only when there are some.
    public func summary(app: String, savedAt: Date, classicRunning: Bool) -> String {
        typealias S = Self
        let parts = [S.workspaces(workspaces)]
            + (browserTabs > 0 ? [S.browserTabs(browserTabs)] : []) + (filePages > 0 ? [S.filePages(filePages)] : [])
            + (sshWorkspaces > 0 ? [S.sshWorkspaces(sshWorkspaces)] : []) + (agentChats > 0 ? [S.agentChats(agentChats)] : [])
        let format = classicRunning
            ? String(localized: "classicImport.preview.summaryAutosaved", defaultValue: "%1$@ from %2$@, autosaved %3$@.", table: "ImportSuggestions", bundle: .localizedModule)
            : String(localized: "classicImport.preview.summarySaved", defaultValue: "%1$@ from %2$@, saved %3$@.", table: "ImportSuggestions", bundle: .localizedModule)
        return String(format: format, ListFormatter.localizedString(byJoining: parts), app, S.savedWhen(savedAt))
    }

    /// "today at 1:47 PM", "yesterday at 9:05 AM", else "Nov 3, 2026 at 1:47 PM", inside a sentence.
    private static let makeSavedWhenFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter(); f.locale = .autoupdatingCurrent; f.timeZone = .autoupdatingCurrent
        f.dateStyle = .medium; f.timeStyle = .short; f.doesRelativeDateFormatting = true
        f.formattingContext = .middleOfSentence; return f
    }

    public static func savedWhen(_ date: Date) -> String {
        let dict = Thread.current.threadDictionary, key = "cmux.ClassicImportPreviewStrings.savedWhen"
        let formatter = (dict[key] as? DateFormatter) ?? { let f = makeSavedWhenFormatter(); dict[key] = f; return f }()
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
        String(localized: "classicImport.preview.chatsResume", defaultValue: "agent terminal sessions resume", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var stillOpen: String {
        String(localized: "classicImport.preview.stillOpen",
               defaultValue: "%@ is still open, so this is its last autosave. Quit it first to bring its latest state.",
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
