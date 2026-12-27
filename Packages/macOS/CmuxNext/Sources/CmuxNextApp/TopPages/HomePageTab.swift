import AppKit
import CmuxNextActions
import CmuxNextHome
import CmuxNextHomeEngine

nonisolated extension InternalPageID {
    /// The native Home as a pane tab (`home.tab`). Its own id: the Home top
    /// page is a `TopPageRoute`, never a page tab.
    static let homeTab = InternalPageID(rawValue: "home-tab")
}

/// The native Home (MessagesLab's list and transcript, `TopHomePageView`)
/// as an internal page tab, so it sits in a split next to any other tab, the
/// channels Home among them. Every tab reads the one `HomeService`
/// (`services.home`): a message sent in one Home shows in every other Home
/// at once. Each `home.tab` run opens one more tab; each tab has its own
/// list selection, composer draft and width. The Home top page
/// (`home.show`) stays as it is.
@MainActor
final class HomePageTab: InternalPageProvider {
    private weak var services: AppServices?
    private var views: [String: TopHomePageView] = [:]
    /// The order the tabs opened in (`debug.home` lists them so).
    private var order: [String] = []
    /// The saved list width every Home tab shares (`HomeSidebarWidth` keeps
    /// one width per key; one key per tab would grow without bound).
    static let widthKey = "home-tab"

    init(services: AppServices) { self.services = services }

    var page: InternalPageID { .homeTab }
    var title: String { HomeStrings.title }
    var symbol: String { "house" }

    func makeView(for key: String, in window: WindowController?) -> NSView {
        guard let services else { return NSView() }
        let view = TopHomePageView(services: services, windowKey: { Self.widthKey })
        views[key] = view
        order.append(key)
        return view
    }

    func tabClosed(_ key: String) {
        views[key] = nil
        order.removeAll { $0 == key }
    }

    /// Open Home tabs by provider key, in the order they opened.
    var tabs: [(key: String, view: TopHomePageView)] {
        order.compactMap { key in views[key].map { (key, $0) } }
    }

    static func open(_ services: AppServices, invocation: ActionInvocation) {
        let targeted = invocation.target?.kind == .pane
        let pane = targeted ? AppActions.scope(services, invocation).pane : nil
        guard !targeted || pane != nil else { return }
        let window = pane?.state.flatMap { services.windows.controller(for: $0.id) } ?? services.windows.active
        services.pages.openNew(.homeTab, in: window, focus: invocation.allowsViewChange, target: pane)
    }
}
