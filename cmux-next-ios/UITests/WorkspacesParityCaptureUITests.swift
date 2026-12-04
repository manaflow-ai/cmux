import XCTest

/// The Workspaces list's parity inventory (I40, the rewrite behind `lists.workspaces`): every state
/// the all-UI-states suite (`AllUIStatesWorkspacesCaptureUITests`) does not reach, in light and in
/// dark. Mac workspace groups (open, folded, the header's menu, a fold tapped), a busy Mac's rows
/// (working spinners, Needs You, rows growing a status line), pull to refresh while it runs, text
/// at its smallest and largest, and a row opening its workspace. The classic list and the new one
/// run the same scenes; `cmuxterm-hq/reports/ios-workspaces-parity-*.html` shows them side by side.
/// See `UIStateCapture.swift`.
final class WorkspacesParityCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let list = ["-cmux-mobile-tab", "workspaces"]
    /// "Ship" open with cmux.com, cmux-next-ios and fleet; "Docs" folded with design system and blog
    /// (`MockData.mockGroups`).
    private static let groups = ["CMUX_MOBILE_MOCK_GROUPS": "1"]
    /// The list rig's busy Mac through the live path (`LiveFloodRig`): 8 working agents whose
    /// titles change 3 times a second, a new workspace every second, agent 1 in and out of Needs You.
    private static let flood = ["CMUX_MOBILE_LIST_SCREEN": "workspaces", "CMUX_MOBILE_LIST_PASSES": "0",
                                "CMUX_MOBILE_LIST_SETTLE": "0", "CMUX_MOBILE_LIST_FLOOD": "8",
                                "CMUX_MOBILE_LIST_FLOOD_ROWS": "120", "CMUX_MOBILE_LIST_FLOOD_TITLE_HZ": "3",
                                "CMUX_MOBILE_LIST_FLOOD_ADD_SECONDS": "1"]

    @MainActor
    private static func header(_ app: XCUIApplication, _ id: String) -> XCUIElement {
        app.descendants(matching: .any)["workspace.group.\(id)"].firstMatch
    }

    /// From the top of the list to the bottom of the screen, slowly, then held: past the 186 pt
    /// that starts a refresh.
    @MainActor
    private static func pullToRefresh(_ app: XCUIApplication) -> String? {
        let list = app.collectionViews["workspaces.list"]
        guard list.waitForExistence(timeout: 20) else { return "no Workspaces list" }
        let top = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        top.press(forDuration: 0.1, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 0.2)
        return nil
    }

    @MainActor
    func testGroups() {
        let g = "I40 Workspaces groups"
        capture([
            Scene(group: g, id: "groups", args: Self.list, env: Self.groups) { app in
                C.wait(Self.header(app, "grp_mock_ship"), "Ship header")
            },
            Scene(group: g, id: "group-folded-by-tap", args: Self.list, env: Self.groups) { app in
                C.steps([{ C.tap(Self.header(app, "grp_mock_ship"), "Ship header") }, { C.pause(1); return nil }])
            },
            Scene(group: g, id: "group-opened-by-tap", args: Self.list, env: Self.groups) { app in
                C.steps([{ C.tap(Self.header(app, "grp_mock_docs"), "Docs header") }, { C.pause(1); return nil }])
            },
            Scene(group: g, id: "group-header-menu", args: Self.list, env: Self.groups) { app in
                C.longPress(Self.header(app, "grp_mock_ship"), "Ship header")
            },
            Scene(group: g, id: "groups-grouped-by-folder", args: Self.list + ["-cmuxMobile.workspaces.groupBy", "folder"],
                  env: Self.groups),
            Scene(group: g, id: "groups-compact", args: Self.list + ["-cmuxMobile.settings.compactWorkspaceList", "YES"],
                  env: Self.groups),
        ])
    }

    @MainActor
    func testBusyMac() {
        let g = "I40 Workspaces busy Mac"
        capture([
            Scene(group: g, id: "busy-top", args: Self.list, env: Self.flood, settle: 6) { app in
                C.wait(app.collectionViews["workspaces.list"], "Workspaces list", timeout: 40)
            },
            Scene(group: g, id: "busy-scrolled", args: Self.list, env: Self.flood, settle: 6) { app in
                C.steps([{ C.wait(app.collectionViews["workspaces.list"], "Workspaces list", timeout: 40) },
                         { C.scrollDown(app, times: 3) }])
            },
        ])
    }

    @MainActor
    func testRefreshAndText() {
        let g = "I40 Workspaces refresh and text"
        capture([
            Scene(group: g, id: "refreshing", args: Self.list, env: ["CMUX_MOBILE_LIST_REFRESH_SECONDS": "8"]) { app in
                Self.pullToRefresh(app)
            },
            Scene(group: g, id: "groups-text-xs", args: Self.list + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXS"],
                  env: Self.groups),
            Scene(group: g, id: "groups-text-ax3", args: Self.list + ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"],
                  env: Self.groups),
            Scene(group: g, id: "row-opens-workspace", args: Self.list) { app in
                C.steps([{ C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") }, { C.pause(0.3); return nil }])
            },
        ])
    }
}
