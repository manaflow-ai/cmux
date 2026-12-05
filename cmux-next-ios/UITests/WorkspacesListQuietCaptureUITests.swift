import XCTest

/// Before/after frames for the Workspaces list's redundant-UI fixes (audit workspaces-05/06/08):
/// - the run in the Mac's order under Needs You has no "Workspaces" title under the page's
///   "Workspaces" title (the Mac's one list has no heading);
/// - Delete Group runs at once, as on the Mac (it keeps every workspace): no "Delete “Ship”?" dialog;
/// - a group header and an offline Mac's fold line draw no press wash while held (the chevron's
///   turn is the feedback). XCUITest can't shoot mid-press; the style is `.cmuxPressLine`, which
///   `check-pressed-state.py` knows as the no-wash look.
/// Mock groups (`CMUX_MOBILE_MOCK_GROUPS=1`): "Ship" open with cmux.com, cmux-next-ios, fleet;
/// "Docs" folded. Run with `ux-parity ui=WorkspacesListQuietCaptureUITests base=SHA`.
final class WorkspacesListQuietCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let list = ["-cmux-mobile-tab", "workspaces", "-cmuxMobile.workspaceGroupFolds.v1", "{}"]
    private static let groups = ["CMUX_MOBILE_MOCK_GROUPS": "1"]
    private static let ship = "workspace.group.grp_mock_ship"

    @MainActor
    func testWorkspacesListQuiet() {
        let g = "Workspaces list quiet"
        capture([
            // Needs You, then the Mac-ordered run (with the Ship and Docs headers) and the asleep Mac's line.
            Scene(group: g, id: "list-groups", args: Self.list, env: Self.groups),
            Scene(group: g, id: "list-groups-end", args: Self.list, env: Self.groups) { app in C.scrollDown(app, times: 2) },
            // The group header's menu, then Delete Group: the frame after the tap.
            Scene(group: g, id: "group-menu", args: Self.list, env: Self.groups) { app in
                C.longPress(app.buttons[Self.ship].firstMatch, "Ship header")
            },
            Scene(group: g, id: "delete-group-after", args: Self.list, env: Self.groups) { app in
                C.steps([
                    { C.longPress(app.buttons[Self.ship].firstMatch, "Ship header") },
                    { C.tap(app.buttons["Delete Group"].firstMatch, "Delete Group") },
                    { C.pause(1.5); return nil },
                ])
            },
        ])
    }
}
