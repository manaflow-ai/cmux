import XCTest

/// Aziz, 2026-12-18: menus make him "chase" their options. With the Mac's agents at work
/// (`CMUX_MOBILE_MOCK_AGENTS_TICK=1`: two folders swap places in the Mac's recent order every 0.3 s),
/// the compose panel's Open Recent swapped its folders under the finger while it was open. It holds
/// the order it opened with now: the folders' places are read eight times over 2.4 s and never move,
/// and a tap on the first folder takes the one that was under the finger (the panel closes).
final class ComposeOpenRecentStillUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    @MainActor
    func testOpenRecentHoldsStillWhileAgentsWork() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_AGENTS_TICK"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces"]
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        Self.pause(4)
        pickTeamIfAsked(app)
        XCTAssertNil(C.tap(C.any(app, "workspaces.new"), "New Workspace compose button"))
        Self.pause(1.2)
        XCTAssertNil(C.tap(C.any(app, "workspaces.openRecent"), "Open Recent"))
        Self.pause(1.6)
        let web = C.any(app, "workspaces.recent.web")
        let ghostty = C.any(app, "workspaces.recent.ghostty")
        XCTAssertTrue(web.exists && ghostty.exists, "Open Recent did not show both folders")
        // Which of the two sits higher, read again and again while the agents work on.
        var orders: [Bool] = []
        for shot in 1 ... 8 {
            orders.append(web.frame.minY < ghostty.frame.minY)
            if shot == 1 || shot == 8 { attachShot(group: "Open Recent while agents work", id: "shot-\(shot)", look: .light, miss: nil) }
            Self.pause(0.3)
        }
        XCTAssertEqual(Set(orders).count, 1, "Open Recent's folders swapped places while it was open: \(orders.map { $0 ? "web first" : "ghostty first" })")
        let first = (orders.first ?? true) ? web : ghostty
        XCTAssertNil(C.tap(first, "the first folder"))
        Self.pause(1.6)
        XCTAssertFalse(C.any(app, "workspaces.openRecent").isHittable, "the panel did not close on the folder's tap")
        app.terminate()
    }
}
