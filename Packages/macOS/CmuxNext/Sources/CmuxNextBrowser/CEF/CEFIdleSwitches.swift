nonisolated extension CEFSwitches {
    /// Chromium's own spare renderer is off: cmux keeps its own spares. `CEFShim` merges every
    /// `disable-features=` entry into one list (`CEFShim/src/command_line_switches.h`) and still strips
    /// guarded security features from it.
    static let spareRendererOff = "disable-features=SpareRendererForSitePerProcess"

    /// Background services cmux does not use, which wake and write to the profile at idle. Component updates
    /// stay on: they deliver the CRLSet and the Certificate Transparency log list, and Chromium stops
    /// enforcing CT once that list is 10 weeks old (docs/security/chrome-parity.md, Component Updater row).
    static let idleDiskWriteOffSwitches = [
        "disable-domain-reliability", "disable-sync",
        "disable-default-apps", "no-pings", "metrics-recording-only",
        "disable-features=OptimizationHints,OptimizationGuideModelDownloading,OptimizationGuideOnDeviceModel,"
            + "MediaRouter,DialMediaRouteProvider,AutofillServerCommunication,InterestFeedContentSuggestions,"
            + "LiveCaption,GlobalMediaControls,BackgroundTracing",
    ]

    /// Every switch above, in launch order.
    static let idleServiceSwitches = [spareRendererOff] + idleDiskWriteOffSwitches
}
