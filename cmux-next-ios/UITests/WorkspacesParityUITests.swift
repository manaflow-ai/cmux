import XCTest

/// The UX parity gate's Workspaces states (rule 8 of `docs/infinite-lists.md`; how it runs:
/// `verify/ux-parity/README.md`). Each scene is one state of the list on fixed data, captured in light
/// and dark, named `uistate~~workspaces-parity~~<state>~~<look>` (`UIStateCaptureCase`). The fleet step
/// `cmux-next-ios-sim.sh ux-parity` runs this suite against the shipped app and against the head, on one
/// simulator, and `scripts/ci/ios_ux_parity.py` diffs the pairs.
///
/// Everything here must reach the same pixels on any implementation of the list that looks the same:
/// - the list rig's 60 seeded rows (`CMUX_MOBILE_LIST_SCREEN=workspaces`), no live ticks, no passes;
/// - scrolls are held drags of fixed lengths (no fling) except `after-fling`, fast swipes that
///   run into the list's end (where a single fling stops is not repeatable on a loaded simulator);
/// - the Mac's changes come from the rig's signals (`RigSignal`: bump, remove, mac-offline), which
///   the shipped app already listens for, so the base needs nothing grafted;
/// - the step turns Reduce Motion on, so no shimmer or transition is mid-flight in a still.
/// Every scene waits until the rows' frames agree twice in a row, then lets the scroll indicator fade.
final class WorkspacesParityUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    static let group = "workspaces-parity"
    static let rowPrefix = "MobileWorkspaceRow-"

    /// The list rig at rest on 60 seeded rows, signals on. `bump` names the row the Mac reports new
    /// activity on; `remove` the one it deletes.
    static func rig(count: Int = 60, bump: String = "", remove: String = "") -> [String: String] {
        ["CMUX_MOBILE_LIST_SCREEN": "workspaces", "CMUX_MOBILE_LIST_COUNT": "\(count)",
         "CMUX_MOBILE_LIST_PASSES": "0", "CMUX_MOBILE_LIST_SETTLE": "0", "CMUX_MOBILE_LIST_SIGNALS": "1",
         "CMUX_MOBILE_LIST_BUMP_ID": bump, "CMUX_MOBILE_LIST_REMOVE_ID": remove]
    }

    static let list = ["-cmux-mobile-tab", "workspaces"]

    @MainActor
    static func listView(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["workspaces.list"].firstMatch
    }

    /// The seeded rows are on screen.
    @MainActor
    static func rows(_ app: XCUIApplication) -> String? {
        guard listView(app).waitForExistence(timeout: 40) else { return "no workspaces.list" }
        return app.buttons["\(rowPrefix)ws-s1"].waitForExistence(timeout: 20) ? nil : "no seeded row ws-s1"
    }

    /// Waits for the rows to stop moving, then for the scroll indicator to fade.
    @MainActor
    static func rest(_ app: XCUIApplication) -> String? {
        _ = RowFrames.settled(listView(app), prefix: rowPrefix)
        pause(1.5)
        return nil
    }

    /// Three held drags up of 300 pt each: the same offset on any list with the same rows.
    @MainActor
    static func middle(_ app: XCUIApplication) -> String? {
        for _ in 0..<3 { RowFrames.drag(listView(app), by: -300) }
        return rest(app)
    }

    /// The Mac changes something, then the list settles.
    @MainActor
    static func signal(_ name: String, _ app: XCUIApplication) -> String? {
        RigSignal.post(name)
        pause(1.0)
        return rest(app)
    }

    @MainActor
    func testWorkspacesParityStates() {
        let g = Self.group
        let list = Self.list
        capture([
            // The list as it opens.
            Scene(group: g, id: "top", args: list, env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.rows(app) }, { Self.rest(app) }])
            },
            // Reading in the middle: 900 pt down, no momentum.
            Scene(group: g, id: "middle", args: list, env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.rows(app) }, { Self.rest(app) }, { Self.middle(app) }])
            },
            // Fast swipes from the top until the flings run into the end of the 60 rows: where a single
            // fling stops depends on how the simulator delivers the touches under load, the end does not.
            // What a paged list shows at its end after a fling (an edge spinner, placeholders) is in it.
            Scene(group: g, id: "after-fling", args: list, env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.rows(app) }, { Self.rest(app) }, {
                    for _ in 0..<4 {
                        Self.listView(app).swipeUp(velocity: .fast)
                        C.pause(0.4)
                    }
                    C.pause(3)
                    return Self.rest(app)
                }])
            },
            // Reading in the middle while a row far below gets new activity: it moves to the top,
            // above the reader, who stays put (rule 3).
            Scene(group: g, id: "insert-above", args: list, env: Self.rig(bump: "ws-s59"), settle: 1) { app in
                C.steps([{ Self.rows(app) }, { Self.rest(app) }, { Self.middle(app) }, { Self.signal("bump", app) }])
            },
            // The first row (already the newest) starts working: its status changes in place.
            Scene(group: g, id: "live-update", args: list, env: Self.rig(bump: "ws-s0"), settle: 1) { app in
                C.steps([{ Self.rows(app) }, { Self.rest(app) }, { Self.signal("bump", app) }])
            },
            // The rows' Mac goes offline: its rows move to the offline section.
            Scene(group: g, id: "section-change", args: list, env: Self.rig(), settle: 1) { app in
                C.steps([{ Self.rows(app) }, { Self.rest(app) }, { Self.signal("mac-offline", app) }])
            },
            // A visible row gets new activity and moves to the top.
            Scene(group: g, id: "reorder", args: list, env: Self.rig(bump: "ws-s3"), settle: 1) { app in
                C.steps([{ Self.rows(app) }, { Self.rest(app) }, { Self.signal("bump", app) }])
            },
            // The Mac's only workspace is closed on the Mac: an online Mac with no rows.
            Scene(group: g, id: "empty", args: list, env: Self.rig(count: 1, remove: "ws-s0"), settle: 1) { app in
                C.steps([
                    { C.wait(Self.listView(app), "workspaces.list", timeout: 40) },
                    { C.wait(app.buttons["\(Self.rowPrefix)ws-s0"], "the one seeded row") },
                    { Self.signal("remove", app) },
                    { C.wait(C.any(app, "workspaces.empty.all"), "the empty state") },
                ])
            },
            // A first launch, nothing cached, the team still loading (its placeholder rows).
            Scene(group: g, id: "loading", args: ["-cmux-mobile-demo", "retry-first-launch"], settle: 3) { app in
                C.wait(C.any(app, "workspaces.loading"), "the loading placeholders", timeout: 30)
            },
            // Nothing cached and the load failed: the error page with Retry.
            Scene(group: g, id: "error", args: ["-cmux-mobile-demo", "retry-workspaces"], settle: 3) { app in
                C.wait(C.any(app, "workspaces.retry"), "the error page's Retry", timeout: 30)
            },
        ])
    }
}
