// The variant switches of this build (VariantSwitch.swift; plans/cmux-next/debug-settings.md,
// "Variants"). A lane whose implementation competes with another adds its switch here: one
// `public static let` and its line in `all`, each on its own line and in name order, so two lanes
// adding switches touch different lines. Its call site reads `VariantSwitch.<name>.current`.
// Remove the switch, and the losing implementation, once the person picks one.

nonisolated extension VariantSwitch {
    /// What a Chromium tab does when its protected (DRM) audio or video cannot play (BrowserDRMFallback).
    public static let browserDRMFallback = VariantSwitch("browser.drmFallback", default: "learned",
        ("off", "Before: a refused key system reopens the tab in a new WebKit tab"),
        ("knownSites", "Also links into browser.siteEngines WebKit sites move; moves keep the tab (lane drmswap)"),
        ("learned", "Also any licence failure moves the tab in place and remembers the site (lane drmswap)"),
        help: "What a Chromium tab does when its protected audio or video cannot play (Spotify, The Roku Channel).")

    /// Whether a terminal mirror checks the daemon's idle screen digest and asks for a snapshot when it drifted
    /// (TerminalSession+DigestRepair, TerminalScreenDigestCheck).
    public static let terminalDigestRepair = VariantSwitch("terminal.digestRepair", default: "on",
        ("on", "Mac mirror checks the daemon's idle screen digest and resyncs on drift (lane T7)"),
        ("off", "Before: the idle digest is ignored"),
        help: "Whether a terminal compares its screen with the daemon's after output goes idle, logs the rows that differ and asks for a fresh snapshot.")

    /// Every switch: Debug Settings > Variants and `cmux debug variants` list these. Empty until a lane
    /// adds one; no placeholder switch ships.
    public static let all: [VariantSwitch] = [
        .browserDRMFallback,
        .terminalDigestRepair,
    ]
}
