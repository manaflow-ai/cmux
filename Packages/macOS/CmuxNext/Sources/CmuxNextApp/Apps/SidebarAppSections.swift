import AppKit
import CmuxNextApps
import CmuxNextSidebar

/// One window's app sections for its sidebar: the platform's
/// `AppSectionProvider`. Per window, because a view has one superview; every
/// mount streams from the app supervisor, which runs one host per app. All
/// chats is not a sidebar section (Lawrence 2026-10-10): it lives on the New
/// Tab page (cx-n0i9). It also draws the window's widget area (`AppWidgetSection`).
@MainActor
final class SidebarAppSections: SidebarAppSectionProvider {
    /// The widget area's section id (never in the layout document).
    static let widgetSectionID = LayoutSectionID("sec_widgets")
    private let provider: AppSectionProvider
    var widgets: AppWidgetSection? { provider.widgets }

    /// This window's helper app as its sidebar (`helper:PATH` in `sidebar.workspaceListApp`; cmux's own otherwise).
    let helperRegion: HelperRegion?

    init(client: AppsClient, isPresented: @escaping (String) -> Bool, helperRegion: HelperRegion? = nil) {
        self.helperRegion = helperRegion
        provider = AppSectionProvider(client: client, isPresented: isPresented)
        provider.showWidgets(place: "sidebar")
    }

    /// A section left the window's layout: its app mount ends on the supervisor.
    func release(_ contribution: String) {
        provider.release(contribution)
    }

    /// Unmounts every app section, widget and workspace list of this window on the supervisor, and ends its sidebar helper.
    func releaseAll() { provider.releaseAll(); helperRegion?.release() }

    /// This window's own workspace list (`cmux.sidebar/1`, opt-in; the built-in list otherwise).
    var workspaceList: WorkspaceList? { provider.workspaceList }

    var onContentChange: (() -> Void)? {
        get { provider.onContentChange }
        set { provider.onContentChange = newValue }
    }

    var providedSections: [LayoutSection] {
        guard let widgets, widgets.isShown else { return [] }
        return [LayoutSection(id: Self.widgetSectionID, title: widgets.title, region: .bottom, content: .app, contribution: AppWidgetSection.contribution)]
    }

    func title(for contribution: String) -> String? {
        provider.title(for: contribution)
    }

    func makeView(for contribution: String) -> NSView? {
        provider.makeView(for: contribution)
    }

    func preferredHeight(for contribution: String, width: CGFloat) -> CGFloat {
        provider.preferredHeight(for: contribution, width: width)
    }
}
