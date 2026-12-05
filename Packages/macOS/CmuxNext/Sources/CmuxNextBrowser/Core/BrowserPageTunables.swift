public import CmuxNextDesign

/// Debug Settings of what a browser page shows before its document paints
/// (DEV and NIGHTLY; Release and RC never activate the store, so they keep the
/// defaults). Labels are English developer text, as for every Debug Settings
/// section (`TunableSection`).
public nonisolated struct BrowserPageTunables {
    public nonisolated init() {}
    public static let section = TunableSection(id: "browserPage", title: "Browser Page Loading", symbol: "square.dashed", order: 49)

    public static var all: [TunableDescriptor] {
        [CEFSpareWindow.pageSetting.descriptor, CEFDrawOnInput.setting.descriptor,
         CEFFramePacing.noFrameRateLimit.descriptor, OmnibarNarrowFit.setting.descriptor, OmnibarNavigationButtons.setting.descriptor]
    }
}
