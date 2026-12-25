import CmuxHomeRender
import CmuxNextCompat
import CmuxNextDesign
import MessagesLabSidebar

extension HomeSidebarView {
    /// Tracks `HomeSidebarHeaderMetrics.current` alongside `app.language` and downloaded language
    /// packs so `MessagesLabSidebar` and `CmuxHomeRender` always read the active `.lproj` bundle.
    func trackedHeaderMetricsAndLanguage() -> HomeSidebarHeaderMetrics {
        _ = DesignSettings.shared.appLanguage
        let sidebarBundle = CmuxSidebarView.packageStrings.inAppLanguage
        let renderBundle = HomeRenderLocalization.packageStrings.inAppLanguage
        HomeRenderLocalization.useStrings(renderBundle)
        list.useStrings(sidebarBundle)
        return HomeSidebarHeaderMetrics.current
    }
}
