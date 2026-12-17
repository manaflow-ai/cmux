public import CmuxNextBrowserImport
import Foundation

/// The cards' words (table `ImportSuggestions`).
public nonisolated struct ImportSuggestionStrings: Sendable {
    public init() {}

    public static var settingsTitle: String { String(localized: "importSuggestions.settings.title", defaultValue: "Found on This Mac", table: "ImportSuggestions", bundle: .localizedModule) }

    // MARK: Facts

    static func profiles(_ count: Int) -> String {
        String(localized: "importSuggestions.facts.profiles", defaultValue: "\(count) profiles", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func sessions(_ count: Int) -> String {
        String(localized: "importSuggestions.facts.sessions", defaultValue: "\(count) sessions", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func threads(_ count: Int) -> String {
        String(localized: "importSuggestions.facts.threads", defaultValue: "\(count) threads", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func workspaces(_ count: Int) -> String {
        String(localized: "importSuggestions.facts.workspaces", defaultValue: "\(count) saved workspaces", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func checkouts(_ count: Int) -> String {
        String(localized: "importSuggestions.facts.checkouts", defaultValue: "\(count) projects", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// cmux Classic's saved session, all of it here already.
    static var classicAllHere: String {
        String(localized: "importSuggestions.facts.classicAllHere", defaultValue: "Every saved workspace is here", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var needsFullDiskAccess: String { String(localized: "importSuggestions.facts.fullDiskAccess", defaultValue: "Needs Full Disk Access", table: "ImportSuggestions", bundle: .localizedModule) }
    static var inUse: String { String(localized: "importSuggestions.facts.inUse", defaultValue: "Already in use", table: "ImportSuggestions", bundle: .localizedModule) }

    static func kind(_ kind: ImportDataKind) -> String {
        switch kind {
        case .history: String(localized: "importSuggestions.kind.history", defaultValue: "history", table: "ImportSuggestions", bundle: .localizedModule)
        case .bookmarks: String(localized: "importSuggestions.kind.bookmarks", defaultValue: "bookmarks", table: "ImportSuggestions", bundle: .localizedModule)
        case .cookies: String(localized: "importSuggestions.kind.cookies", defaultValue: "cookies", table: "ImportSuggestions", bundle: .localizedModule)
        case .passwords: String(localized: "importSuggestions.kind.passwords", defaultValue: "passwords", table: "ImportSuggestions", bundle: .localizedModule)
        case .openTabs, .extensions, .searchEngines: ""
        }
    }

    // MARK: What you get

    static func browserSignedIn(_ browser: String) -> String {
        String(localized: "importSuggestions.benefit.browserSignedIn",
               defaultValue: "Sites you're signed into in \(browser) stay signed in here, and your history fills the address bar.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func browserHistory(_ browser: String) -> String {
        String(localized: "importSuggestions.benefit.browserHistory", defaultValue: "Your \(browser) history and bookmarks fill cmux's address bar.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var safariAccess: String {
        String(localized: "importSuggestions.benefit.safariAccess",
               defaultValue: "Turn on Full Disk Access for cmux in System Settings to bring Safari's history and bookmarks.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var claudeCode: String {
        String(localized: "importSuggestions.benefit.claudeCode",
               defaultValue: "Your Claude Code history becomes searchable chats. Open one to pick up where you left off.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var codex: String {
        String(localized: "importSuggestions.benefit.codex",
               defaultValue: "Your Codex threads become searchable chats. Open one to pick up where you left off.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var classic: String {
        String(localized: "importSuggestions.benefit.classic", defaultValue: "Your Classic workspaces open here, with their tabs, folders and agent chats.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var conductor: String {
        String(localized: "importSuggestions.benefit.conductor",
               defaultValue: "Your workspaces open here in place, on their branches, with their chats.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The Move this Mac to AutoCloud card's title.
    static var moveToAutoCloud: String {
        String(localized: "importSuggestions.title.moveToAutoCloud", defaultValue: "Move This Mac to AutoCloud", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var autoCloud: String {
        String(localized: "importSuggestions.benefit.autoCloud",
               defaultValue: "Each project gets its own cloud machine with its setup, your uncommitted changes and your settings. Nothing on this Mac changes.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var classicAgain: String {
        String(localized: "importSuggestions.benefit.classicAgain",
               defaultValue: "Import again to reopen Classic workspaces you closed here. Ones still open aren't duplicated.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var iterm2: String {
        String(localized: "importSuggestions.benefit.iterm2", defaultValue: "Your iTerm2 colors become a cmux terminal theme you can pick in Appearance.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var ghostty: String {
        String(localized: "importSuggestions.benefit.ghostty", defaultValue: "cmux terminals already use your Ghostty config: fonts, theme and keys.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func request(site: String) -> String {
        String(localized: "importSuggestions.benefit.request",
               defaultValue: "You stay signed in to \(site) in cmux's browser. Only that site's cookies come over.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func requestTitle(browser: String, site: String) -> String {
        String(localized: "importSuggestions.request.title", defaultValue: "Import \(browser) cookies for \(site)",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func requestedBy(_ name: String) -> String {
        String(localized: "importSuggestions.request.by", defaultValue: "Asked by \(name)", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var chief: String { String(localized: "importSuggestions.request.chief", defaultValue: "Chief", table: "ImportSuggestions", bundle: .localizedModule) }

    // MARK: Buttons

    public static var importButton: String { String(localized: "importSuggestions.button.import", defaultValue: "Import", table: "ImportSuggestions", bundle: .localizedModule) }
    static var showChats: String { String(localized: "importSuggestions.button.showChats", defaultValue: "Show Chats", table: "ImportSuggestions", bundle: .localizedModule) }
    static var importWorkspaces: String { String(localized: "importSuggestions.button.importWorkspaces", defaultValue: "Import Workspaces", table: "ImportSuggestions", bundle: .localizedModule) }
    static var importAgain: String { String(localized: "importSuggestions.button.importAgain", defaultValue: "Import Again", table: "ImportSuggestions", bundle: .localizedModule) }
    static var importColors: String { String(localized: "importSuggestions.button.importColors", defaultValue: "Import Colors", table: "ImportSuggestions", bundle: .localizedModule) }
    static var review: String { String(localized: "importSuggestions.button.review", defaultValue: "Review", table: "ImportSuggestions", bundle: .localizedModule) }
    public static var notNow: String { String(localized: "importSuggestions.button.notNow", defaultValue: "Not Now", table: "ImportSuggestions", bundle: .localizedModule) }
    static var resume: String { String(localized: "importSuggestions.button.resume", defaultValue: "Resume", table: "ImportSuggestions", bundle: .localizedModule) }
    // retry-prompt-ok: running an import again reads another app's data and may ask for Full Disk Access or a keychain password
    static var retry: String { String(localized: "importSuggestions.button.retry", defaultValue: "Try Again", table: "ImportSuggestions", bundle: .localizedModule) }
    static var more: String { String(localized: "importSuggestions.button.more", defaultValue: "More Options…", table: "ImportSuggestions", bundle: .localizedModule) }
    static var showAgain: String { String(localized: "importSuggestions.button.showAgain", defaultValue: "Show Again", table: "ImportSuggestions", bundle: .localizedModule) }
    static var openConfig: String { String(localized: "importSuggestions.button.openConfig", defaultValue: "Open Config", table: "ImportSuggestions", bundle: .localizedModule) }
    static var openSystemSettings: String { String(localized: "importSuggestions.button.openSystemSettings", defaultValue: "Open System Settings", table: "ImportSuggestions", bundle: .localizedModule) }
    static var openAppearance: String { String(localized: "importSuggestions.button.openAppearance", defaultValue: "Open Appearance", table: "ImportSuggestions", bundle: .localizedModule) }
    static var done: String { String(localized: "importSuggestions.button.done", defaultValue: "Done", table: "ImportSuggestions", bundle: .localizedModule) }

    // MARK: Status

    static var running: String { String(localized: "importSuggestions.status.running", defaultValue: "Importing…", table: "ImportSuggestions", bundle: .localizedModule) }
    static var interrupted: String { String(localized: "importSuggestions.status.interrupted", defaultValue: "Paused when cmux quit. Resume to finish.", table: "ImportSuggestions", bundle: .localizedModule) }
    static var needsPerson: String {
        String(localized: "importSuggestions.status.needsPerson", defaultValue: "Paused. Resume to finish; macOS may ask for your password.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var declined: String { String(localized: "importSuggestions.status.declined", defaultValue: "Stopped: access wasn't allowed.", table: "ImportSuggestions", bundle: .localizedModule) }
    static var sourceGone: String { String(localized: "importSuggestions.status.sourceGone", defaultValue: "Stopped: the data is no longer there.", table: "ImportSuggestions", bundle: .localizedModule) }
    static var failed: String { String(localized: "importSuggestions.status.failed", defaultValue: "The import didn't finish.", table: "ImportSuggestions", bundle: .localizedModule) }
    static func done(_ summary: String) -> String {
        String(localized: "importSuggestions.status.done", defaultValue: "Done: \(summary)", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var doneNothing: String { String(localized: "importSuggestions.status.doneNothing", defaultValue: "Done. Nothing new to bring over.", table: "ImportSuggestions", bundle: .localizedModule) }
    static var doneChats: String { String(localized: "importSuggestions.status.doneChats", defaultValue: "Your chats are searchable in cmux.", table: "ImportSuggestions", bundle: .localizedModule) }
    static var doneTheme: String { String(localized: "importSuggestions.status.doneTheme", defaultValue: "Your colors are a theme now.", table: "ImportSuggestions", bundle: .localizedModule) }
    static var doneClassic: String { String(localized: "importSuggestions.status.doneClassic", defaultValue: "Your Classic workspaces are open.", table: "ImportSuggestions", bundle: .localizedModule) }

    static var doneConductor: String { String(localized: "importSuggestions.status.doneConductor", defaultValue: "Your workspaces are open.", table: "ImportSuggestions", bundle: .localizedModule) }
    /// A Move to AutoCloud run's end: the projects that got machines.
    static func movedProjects(_ count: Int) -> String {
        String(localized: "importSuggestions.status.movedProjects", defaultValue: "Moved \(count) projects to AutoCloud", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// A cmux Classic import's end: the workspaces this run opened.
    static func importedSessions(_ count: Int) -> String {
        String(localized: "importSuggestions.status.importedSessions", defaultValue: "Imported \(count) sessions", table: "ImportSuggestions", bundle: .localizedModule)
    }

    static func pages(_ count: Int) -> String {
        String(localized: "importSuggestions.count.pages", defaultValue: "\(count) pages", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func bookmarks(_ count: Int) -> String {
        String(localized: "importSuggestions.count.bookmarks", defaultValue: "\(count) bookmarks", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static func cookies(_ count: Int) -> String {
        String(localized: "importSuggestions.count.cookies", defaultValue: "\(count) cookies", table: "ImportSuggestions", bundle: .localizedModule)
    }

    // MARK: Refusals and the Home row

    public static func noSuchCard(_ id: String) -> String {
        String(localized: "importSuggestions.refusal.noSuchCard", defaultValue: "No import card \(id).", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func unknownBrowser(_ name: String) -> String {
        String(localized: "importSuggestions.refusal.unknownBrowser", defaultValue: "cmux can't import from \(name).", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func invalidSite(_ site: String) -> String {
        String(localized: "importSuggestions.refusal.invalidSite", defaultValue: "\(site) is not a site name, like github.com.", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func unknownButton(_ action: String) -> String {
        String(localized: "importSuggestions.refusal.unknownButton", defaultValue: "An import card has no \(action) button.", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var settingsEmpty: String {
        String(localized: "importSuggestions.settings.empty", defaultValue: "Nothing to bring over right now. cmux looks again when you come back to it.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// `import.card` start, resume or try again from an agent, a script or another client.
    public static var personOnly: String {
        String(localized: "importSuggestions.refusal.personOnly", defaultValue: "Only you can start an import: press its button in cmux.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The native question a page's Import, Resume or Try Again asks first ("Import from Chrome?").
    public static func confirmTitle(_ name: String) -> String {
        String(localized: "importSuggestions.confirm.title", defaultValue: "Import from \(name)?", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// That question's button: the card's own word for the press.
    public static func confirmButton(_ action: ImportCardAction) -> String {
        switch action {
        case .resume: resume
        case .retry: retry
        case .replace: replaceConfirm
        case .start, .dismiss, .restore, .more, .open, .hide: importButton
        }
    }
    // MARK: Another cmux install (`cmux import`)

    /// The dry run's items this build lacks, and what Import makes ("12 new").
    static func installNew(_ count: Int) -> String {
        String(localized: "importSuggestions.facts.installNew", defaultValue: "\(count) new", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The dry run's items this build has with another value ("3 different").
    static func installDiffer(_ count: Int) -> String {
        String(localized: "importSuggestions.facts.installDiffer", defaultValue: "\(count) different", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func install(_ name: String) -> String {
        String(localized: "importSuggestions.benefit.install",
               defaultValue: "Your settings, keybindings, themes and setup from \(name) come over. Values you already set here are kept.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var replaceButton: String {
        String(localized: "importSuggestions.button.replace", defaultValue: "Replace Differing…", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// Replace Differing…'s question.
    public static func replaceTitle(_ name: String) -> String {
        String(localized: "importSuggestions.replace.title", defaultValue: "Replace differing values with those from \(name)?",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func replaceDetail(_ name: String) -> String {
        String(localized: "importSuggestions.replace.detail", defaultValue: "Where a value here differs, Replace takes the one from \(name).",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var replaceBackup: String {
        String(localized: "importSuggestions.replace.backup", defaultValue: "Every file it changes is backed up first.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var replaceConfirm: String {
        String(localized: "importSuggestions.button.replaceConfirm", defaultValue: "Replace", table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var doneInstall: String {
        String(localized: "importSuggestions.status.doneInstall", defaultValue: "Imported. Values you set here were kept.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    static var doneInstallReplaced: String {
        String(localized: "importSuggestions.status.doneInstallReplaced", defaultValue: "Imported, with differing values replaced. A backup was kept.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The first launch's offer ("Bring your setup from cmux NIGHTLY?").
    public static func offerTitle(_ name: String) -> String {
        String(localized: "importSuggestions.offer.title", defaultValue: "Bring your setup from \(name)?", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var offerLater: String {
        String(localized: "importSuggestions.offer.later", defaultValue: "You can import any time from Settings › Import.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The offer when Ghostty's config is the only source.
    public static var offerGhostty: String {
        String(localized: "importSuggestions.offer.ghostty",
               defaultValue: "Ghostty’s font, theme, cursor and opacity become cmux settings. Values you already set here are kept.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func offerDone(_ name: String) -> String {
        String(localized: "importSuggestions.offer.done", defaultValue: "Imported your setup from \(name).", table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static func offerFailed(_ name: String) -> String {
        String(localized: "importSuggestions.offer.failed", defaultValue: "Some of the setup from \(name) didn’t come over. Settings › Import shows what’s left.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }

    public static var cardsOff: String { String(localized: "importSuggestions.refusal.off", defaultValue: "Import suggestions are turned off in Debug Settings.", table: "ImportSuggestions", bundle: .localizedModule) }

    /// "history, cookies and bookmarks" in the person's language.
    static func list(_ items: [String]) -> String {
        ListFormatter.localizedString(byJoining: items.filter { !$0.isEmpty })
    }
}
