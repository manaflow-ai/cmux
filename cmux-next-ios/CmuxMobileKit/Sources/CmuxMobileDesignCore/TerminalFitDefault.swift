import Foundation

/// The Fit to Phone default, read by both the terminal (`CmuxMobilePreferences.terminalFitToPhone`)
/// and Settings (`SettingsStore.terminalFitToPhone`). One constant, as ``TerminalScrollDefault``: after
/// #69185 flipped the terminal's copy to on, Settings kept its own `false`, so the toggle showed Off
/// while every page claimed the phone's grid.
///
/// On: the phone claims its grid and the Mac's terminal resizes to it, the original terminal from
/// before #49901 (Leo, 2026-11-29: "well ios terminal still doesnt look restored"). Off keeps the
/// Mac's grid and the phone re-wraps it (`TerminalProjectingSession`). A choice stored after
/// ``forgetProjectionEraChoices(_:)`` ran stays.
public enum TerminalFitDefault {
    public static let fitToPhone = true

    /// Set once ``forgetProjectionEraChoices(_:)`` has run on this install.
    public static let originalGridRestoredKey = "cmuxMobile.terminal.originalGridRestored"
    /// Settings → Terminal → Fit to Phone (`CmuxMobilePreferences.Key.terminalFitToPhone`).
    public static let globalKey = "cmuxMobile.settings.terminalFitToPhone"
    /// One key per program (`TerminalFitToPhoneMemory.keyPrefix`).
    public static let programKeyPrefix = "cmuxMobile.terminal.fitToPhone."

    /// Once per install: drops every stored Fit to Phone "off", the global one and each
    /// program's. Those were saved while projection was the default (#49901 to #69185),
    /// and the flipped default never reached them: a terminal whose program had one still
    /// opened as the projection (Leo, 2026-11-30: "we can just put beack all the beahviour
    /// that wee switched"). A stored "on" is the original terminal already and stays; an
    /// "off" chosen after this ran stays too. Returns whether it dropped anything.
    @discardableResult
    public static func forgetProjectionEraChoices(_ defaults: UserDefaults) -> Bool {
        guard !defaults.bool(forKey: originalGridRestoredKey) else { return false }
        defaults.set(true, forKey: originalGridRestoredKey)
        var dropped = false
        for (key, value) in defaults.dictionaryRepresentation()
        where key == globalKey || (key.hasPrefix(programKeyPrefix)) {
            guard value as? Bool == false else { continue }
            defaults.removeObject(forKey: key)
            dropped = true
        }
        return dropped
    }
}
