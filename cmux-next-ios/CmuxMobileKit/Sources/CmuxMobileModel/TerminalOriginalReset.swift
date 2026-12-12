import Foundation

/// The one-time return to the original phone terminal on a phone that stored projection-era
/// choices (Leo, 2026-11-30: "we can just put beack all the beahviour that wee switched").
///
/// The original terminal: the phone claims its grid, the Mac's PTY resizes to it (59x38,
/// 72x39 and so on) and the Mac feeds that grid to the phone; a drag in a full-screen app
/// scrolls the app line by line. #69185 and #60338 made those the defaults again, but a
/// choice stored while projection was the default (11-22 to 11-30) still wins over a
/// default: Fit to Phone off (globally or for one program), Plain Scroll on, Zoom
/// Full-Screen Apps on, and the programs the projection fitted. Those are removed once, so
/// every terminal page reads the restored defaults. A choice made after this runs stays.
///
/// Runs at launch before anything reads them. Idempotent: ``doneKey`` marks it done.
public enum TerminalOriginalReset {
    static let doneKey = "cmuxMobile.terminalOriginalReset.v1"
    /// Settings keys whose stored value replaces a restored default.
    static let keys = [
        "cmuxMobile.settings.terminalFitToPhone",
        "cmuxMobile.settings.terminalPlainScroll",
        "cmuxMobile.settings.terminalZoomFullScreenApps",
        // `TerminalFitMemory`: programs a projecting phone fitted.
        "cmuxMobile.terminalFitPrograms",
    ]
    /// `TerminalFitToPhoneMemory`: Fit to Phone per program.
    static let perProgramPrefix = "cmuxMobile.terminal.fitToPhone."

    /// Returns the keys it removed (sorted); empty once done.
    @discardableResult
    public static func runIfDue(defaults: UserDefaults = .standard) -> [String] {
        guard !defaults.bool(forKey: doneKey) else { return [] }
        let stored = defaults.dictionaryRepresentation().keys
        let removed = stored.filter { keys.contains($0) || $0.hasPrefix(perProgramPrefix) }.sorted()
        for key in removed { defaults.removeObject(forKey: key) }
        defaults.set(true, forKey: doneKey)
        return removed
    }

    #if DEBUG
    /// The UI test's projection-era phone: Fit to Phone Off globally and for zsh, reset not run yet.
    public static func seedProjectionEraForTesting(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: doneKey)
        defaults.set(false, forKey: keys[0])
        defaults.set(false, forKey: perProgramPrefix + "zsh")
    }
    #endif
}
