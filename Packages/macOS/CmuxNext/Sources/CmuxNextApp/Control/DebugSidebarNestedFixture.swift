#if DEBUG
import AppKit
import CmuxNextAgentPane
import CmuxNextDesign
import CmuxNextRemote
import CmuxNextSettings
import CmuxNextSidebar

/// `debug.sidebar_nested_fixture {scenario, window?, pull_requests?}` (nested-groups prototype): the window's sidebar shows
/// a fixture tree of groups inside groups (`SidebarNestedFixture`) at the scenario's width, with its
/// rails and drag; `scenario: "off"` brings the live rows back. Answers the scenario and the rows drawn.
@MainActor
struct DebugSidebarNestedFixture {
    let services: AppServices

    static func show(_ params: [String: JSONValue], services: AppServices) -> JSONValue {
        DebugSidebarNestedFixture(services: services).show(params)
    }

    func show(_ params: [String: JSONValue]) -> JSONValue {
        let name = params["scenario"]?.stringValue ?? "deep"
        guard let controller = services.windows.controllers.first(where: { c in params["window"]?.stringValue.map { $0 == c.state.id } ?? true })
                ?? services.windows.active else {
            return .object(["error": .string("no window")])
        }
        let sidebar = controller.sidebar
        if name == "off" {
            sidebar.container.showNestedFixture(nil)
            sidebar.rows.fixture = nil
            return .object(["scenario": .string("off")])
        }
        guard let scenario = SidebarNestedFixture.Scenario(rawValue: name) else {
            return .object(["error": .string("unknown scenario"),
                            "available": .array(SidebarNestedFixture.Scenario.allCases.map { .string($0.rawValue) })])
        }
        let fixture = SidebarNestedFixture(scenario: scenario)
        sidebar.restore(width: fixture.width, hidden: false)
        sidebar.model.filterText = ""
        sidebar.rows.fixture = fixture.sections
        // The needs-you scenario's who-started-whom, while the session tree is on (the feed's next pass replaces it).
        if !fixture.parents.isEmpty, var tree = SidebarSessionTree.shared.state {
            tree.parents.merge(fixture.parents) { _, fixture in fixture }
            SidebarSessionTree.shared.state = tree
        }
        // `pull_requests: true`: a failing pull request badge on every fixture row, for hover captures of the ✕ beside
        // it (https://github.com/manaflow-ai/cmux/issues/48363); the feed's next pass replaces them.
        if params["pull_requests"]?.boolValue == true {
            let badge = SidebarPullRequestBadge(count: 1, status: .failing, items: [
                SidebarPullRequestItem(url: "https://github.com/o/r/pull/1", repository: "o/r", number: 1, title: "Fixture PR", state: .failing),
            ])
            let ids = fixture.sections.flatMap(\.workspaces).map(\.id)
            SidebarSessionTree.shared.pullRequests = Dictionary(ids.map { ($0, badge) }) { first, _ in first }
        }
        sidebar.container.layoutSubtreeIfNeeded()
        sidebar.container.showNestedFixture(fixture)
        return .object(["scenario": .string(scenario.rawValue), "width": .number(fixture.width),
                        "window": .string(controller.state.id)])
    }
}
#endif
