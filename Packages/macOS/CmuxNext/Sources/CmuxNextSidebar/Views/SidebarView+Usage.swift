import AppKit

/// The footer's plan usage readout (Leo 2026-12-10: "the bottom left i wanted the usage as an option"): the view
/// (``SidebarUsageView``, placed by ``SidebarFooterBand/placeUsage(before:after:)``), its data and the app's side.
extension SidebarView {
    /// The readout on the footer line after the profile avatar and the Live marks; `sidebar.showUsage` hides it, and
    /// so does having no usage to show.
    public var usageView: SidebarUsageView { usageFeed.view }

    /// What the readout shows; ``usageFeed`` sets it from acpmux's `_acpmux/accounts/usage`.
    public var usage: SidebarUsage? {
        get { usageView.usage }
        set {
            guard newValue != usageView.usage else { return }
            usageView.usage = newValue
            needsLayout = true
        }
    }

    /// Whether the readout may show here (`sidebar.showUsage` on, `sidebar.noFade` off): nothing is read otherwise.
    public var showsUsage: Bool { design.sidebarSections.showUsage && !design.sidebarSections.noFade }

    /// The app's side of the readout: acpmux's reply and Settings > Usage. Setting it reads once.
    public var usageHost: SidebarUsageHost? {
        get { usageFeed.host }
        set {
            usageFeed.host = newValue
            usageFeed.apply = { [weak self] in self?.usage = $0 }
            usageFeed.shows = { [weak self] in self?.showsUsage ?? false }
            usageView.onPress = { [weak self] in self?.usageFeed.host?.sidebarUsageOpen() }
            usageView.onHover = { [weak self] in self?.usageFeed.refresh() }
            usageFeed.refresh()
        }
    }
}
