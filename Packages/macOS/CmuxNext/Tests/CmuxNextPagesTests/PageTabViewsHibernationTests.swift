import AppKit
@testable import CmuxNextPages
import Testing

@MainActor
@Suite struct PageTabViewsHibernationTests {
    @Test func releaseViewForHibernationPreservesRouteAndRebuildsOnNextViewRequest() {
        var builds: [(key: String, route: String?)] = []
        let views = PageTabViews { key, route in
            builds.append((key, route))
            return NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        }
        views.restore("#/pr/42", for: "tab-1")
        let first = views.view(for: "tab-1")
        #expect(views.canHibernateView(for: "tab-1"))
        #expect(views.route(for: "tab-1") == "#/pr/42")
        #expect(builds.count == 1)

        // Hibernating clears the cached view while keeping the route intact.
        views.releaseViewForHibernation("tab-1")
        #expect(views.route(for: "tab-1") == "#/pr/42")

        // Next show rebuilds a fresh view on the exact same route.
        let second = views.view(for: "tab-1")
        #expect(second !== first)
        #expect(builds.count == 2)
        #expect(builds[1].route == "#/pr/42")

        // Full tabClosed clears route as well.
        views.tabClosed("tab-1")
        #expect(views.route(for: "tab-1") == nil)
    }
}
