public import Foundation

/// The classic import prompt's words (table `ImportSuggestions`): a short title, at most one short line under it,
/// and Import / Not Now. Before the daemon read the save the line says what comes over; after it, the title carries
/// the count and the line shows only a caution that applies (an interrupted import's workspaces close, or classic is
/// still open), else nothing. What stayed behind is said by the toast after the import, not here.
public nonisolated struct ClassicImportPreviewStrings: Equatable, Sendable {
    /// Workspaces an interrupted import left behind, which close first (their terminals end).
    public var cleanup: Int

    public init(cleanup: Int = 0) {
        self.cleanup = cleanup
    }

    public static var consentTitle: String {
        String(localized: "classicImport.preview.consentTitle", defaultValue: "Import from classic cmux?",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The consent prompt's one line: what comes over, before any classic file was read.
    public static var consentLine: String {
        String(localized: "classicImport.preview.consentLine", defaultValue: "Your workspaces, settings and agent chats come over.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    public static var title: String {
        String(localized: "classicImport.preview.title", defaultValue: "Import your classic cmux workspaces?", table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// The read save's title: the count is the scope of the import, so it needs no line to explain it.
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

    /// The read save's one line for classic app `app` (as its Dock names it), or nil when no caution applies: the
    /// interrupted import's workspaces first (they close, and their terminals end), else Quit it first while it runs.
    public func line(app: String, classicRunning: Bool) -> String? {
        if cleanup > 0 { return Self.interruptedClose(cleanup) }
        if classicRunning { return String(format: Self.quitFirst, app) }
        return nil
    }

    public static func interruptedClose(_ count: Int) -> String {
        String(localized: "classicImport.preview.interruptedClose",
               defaultValue: "\(count) workspaces left by an interrupted import close first, and their terminals end.",
               table: "ImportSuggestions", bundle: .localizedModule)
    }
    /// "Quit cmux NIGHTLY first to import its latest state.": classic is open, so the import reads its last autosave.
    public static var quitFirst: String {
        String(localized: "classicImport.preview.quitFirst", defaultValue: "Quit %@ first to import its latest state.",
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
