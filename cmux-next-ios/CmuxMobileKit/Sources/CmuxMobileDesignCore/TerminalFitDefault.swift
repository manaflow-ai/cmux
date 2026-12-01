import Foundation

/// The Fit to Phone default, read by both the terminal (`CmuxMobilePreferences.terminalFitToPhone`)
/// and Settings (`SettingsStore.terminalFitToPhone`). One constant, as ``TerminalScrollDefault``: after
/// #69185 flipped the terminal's copy to on, Settings kept its own `false`, so the toggle showed Off
/// while every page claimed the phone's grid.
///
/// On: the phone claims its grid and the Mac's terminal resizes to it, the original terminal from
/// before #49901 (Leo, 2026-11-29: "well ios terminal still doesnt look restored"). Off keeps the
/// Mac's grid and the phone re-wraps it (`TerminalProjectingSession`). A stored choice stays, once
/// ``restoreLiteralMirrorOnce(_:)`` has run.
public enum TerminalFitDefault {
    public static let fitToPhone = true

    /// Settings → Terminal → Fit to Phone (`CmuxMobilePreferences.Key.terminalFitToPhone`).
    public static let globalKey = "cmuxMobile.settings.terminalFitToPhone"
    /// A program's own choice from the page menu or title (`TerminalFitToPhoneMemory.keyPrefix`).
    public static let programKeyPrefix = "cmuxMobile.terminal.fitToPhone."
    /// Set once the stored projection choices were cleared on this install.
    public static let restoredKey = "cmuxMobile.terminal.literalMirrorRestored.v1"

    /// Brings back the literal Mac mirror on a phone that stored Off (Leo, 2026-11-30: "we can
    /// just put beack all the beahviour that wee switched"). #69185 flipped the default to on,
    /// but a stored Off still won: the global toggle (Settings showed Off until #70514, so turning
    /// it "on and off" stored it) and every program's "Keep the Mac's Size" from the projection
    /// era. Once per install, those stored Offs are forgotten, so every terminal claims the
    /// phone's grid, the Mac resizes to it, and the phone shows the Mac's rows as they are.
    /// A choice made after this stays. Stored Ons and launch arguments are untouched.
    public static func restoreLiteralMirrorOnce(_ defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: restoredKey) else { return }
        defaults.set(true, forKey: restoredKey)
        // A launch argument reads as a string ("NO"), not a stored choice: it is left alone.
        let keys = defaults.dictionaryRepresentation().keys
        for key in keys where key == globalKey || key.hasPrefix(programKeyPrefix) {
            if let value = defaults.object(forKey: key) as? Bool, value == false {
                defaults.removeObject(forKey: key)
            }
        }
    }
}
