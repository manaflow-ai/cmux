/// The Fit to Phone default, read by both the terminal (`CmuxMobilePreferences.terminalFitToPhone`)
/// and Settings (`SettingsStore.terminalFitToPhone`). One constant, as ``TerminalScrollDefault``: after
/// #69185 flipped the terminal's copy to on, Settings kept its own `false`, so the toggle showed Off
/// while every page claimed the phone's grid.
///
/// On: the phone claims its grid and the Mac's terminal resizes to it, the original terminal from
/// before #49901 (Leo, 2026-11-29: "well ios terminal still doesnt look restored"). Off keeps the
/// Mac's grid and the phone re-wraps it (`TerminalProjectingSession`). A stored choice stays.
public enum TerminalFitDefault {
    public static let fitToPhone = true
}
