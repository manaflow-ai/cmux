public import Foundation

extension CmuxSidebarView {
    /// This package's own resource bundle (`CmuxMessagesLab_MessagesLabSidebar.bundle`).
    /// A host that picks `app.language` or downloads language packs on first use hands
    /// ``useStrings(_:)`` its resolved `.lproj` bundle (`Bundle.inAppLanguage`).
    public static var packageStrings: Bundle { .module }

    /// Switches every `MessagesLabSidebar` string read (`SidebarLocalizable`) to `bundle` and
    /// refreshes visible rows and filters when the bundle changes.
    public func useStrings(_ bundle: Bundle) {
        guard SidebarLocalization.bundle !== bundle else { return }
        SidebarLocalization.bundle = bundle
        if layoutHeader == nil {
            controller.availableFilters = Self.filters(filterSources)
        }
        controller.reloadData() // visible-only: SidebarController virtualizes rows via its scroll view; reload refreshes localized strings on language switch
        needsDisplay = true
    }
}
