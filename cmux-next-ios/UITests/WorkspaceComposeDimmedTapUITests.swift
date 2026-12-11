import XCTest

/// New Workspace's + (the compose button at the bottom right of Workspaces) takes its own tap in
/// every state (Aziz, 2026-12-09: "Our bottom right + button in iOS app doesnt accept clicks (clicks
/// go to the workspace row underneath it) when everything is dimmed (e.g. app is Updating)").
///
/// On `-cmux-mobile-demo updating-workspaces-unlinked` (DemoDriver+UpdatingToast.swift) the list's
/// rows turn to their last-known, dimmed rows while every Mac's link connects again, so no Mac can
/// take a new workspace and the + is dimmed over the rows; "Updating…" shows in the top toast after
/// its 10 s bound. With a workspace row under the +, a tap on the + must:
/// - not open that row's workspace (the base did on iOS 26.5: the disabled button let the tap
///   through to the row; on iOS 27.2 the disabled button swallowed it with no word);
/// - say why in the app's toast ("Not connected to Mac Studio. Reconnecting…").
/// Then, with the list answered and the link up, a tap on the + over a row opens its panel, not the
/// row (on iOS 26.5 the list under the + took that tap too). Light and dark;
/// each step attaches a frame (`compose-dimmed-<step>-<look>`).
final class WorkspaceComposeDimmedTapUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testDimmedPlusTakesItsTapLight() { run("light") }
    @MainActor func testDimmedPlusTakesItsTapDark() { run("dark") }

    /// The list answers this long after the page shows: past the Updating toast's 10 s bound and
    /// the dimmed steps, short enough to see the + work again in the same run.
    static let updateSeconds: TimeInterval = 40

    @MainActor
    private func run(_ look: String) {
        let app = launch(look)
        defer { app.terminate() }
        let shown = Date()
        let plus = app.descendants(matching: .any)["workspaces.new"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 30), "\(look): the compose button\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "\(look): the rows\n\(app.debugDescription)")
        attach(app, "compose-dimmed-0-normal-\(look)")

        // "Updating…": the list dimmed, the + dimmed.
        let updating = app.descendants(matching: .any)["workspaces.updating"].firstMatch
        XCTAssertTrue(updating.waitForExistence(timeout: 20), "\(look): the Updating toast\n\(app.debugDescription)")
        pause(0.8)

        // A workspace row under the +.
        guard let row = rowUnder(plus, in: app) else {
            attach(app, "compose-dimmed-x-no-row-under-plus-\(look)")
            XCTFail("\(look): no workspace row under the + \(plus.frame)\n\(app.debugDescription)")
            return
        }
        let rowID = row.identifier
        attach(app, "compose-dimmed-1-updating-\(look)")
        attachNote("compose-dimmed-frames-\(look)", "plus \(plus.frame); row \(rowID) \(row.frame)")

        // The tap where a person taps: the +'s middle.
        let center = CGPoint(x: plus.frame.midX, y: plus.frame.midY)
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: center.x, dy: center.y)).tap()

        // The toast lives about 4 s: its frame and words are taken the moment it shows.
        let reason = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Reconnecting…")).firstMatch
        let saidWhy = reason.waitForExistence(timeout: 5)
        attach(app, "compose-dimmed-2-after-tap-\(look)")
        let words = (try? reason.snapshot().label) ?? "-"
        attachNote("compose-dimmed-toast-\(look)", words)
        let wsID = rowID.replacingOccurrences(of: "workspace.row.", with: "")
        let page = app.descendants(matching: .any)["workspace.\(wsID)"].firstMatch
        let opened = page.waitForExistence(timeout: 2)
        if opened { attach(app, "compose-dimmed-2b-row-opened-\(look)") }
        XCTAssertFalse(opened, "\(look): the tap on + went through to the row under it (\(rowID)) and opened its workspace")
        XCTAssertTrue(saidWhy, "\(look): a tap on the dimmed + says why\n\(app.debugDescription)")
        XCTAssertTrue(plus.exists && plus.isHittable, "\(look): the list is still on screen with its +")
        if opened { return }

        // Answered and linked: the + opens its panel as before.
        let left = Self.updateSeconds + 3 - Date().timeIntervalSince(shown)
        if left > 0 { pause(left) }
        let gone = NSPredicate(format: "exists == false")
        _ = XCTWaiter().wait(for: [expectation(for: gone, evaluatedWith: updating)], timeout: 15)
        pause(1)
        // Away to Settings and back: the + takes its tap on a page that came back, too.
        let settingsTab = app.tabBars.buttons["Settings"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 5), "\(look): the Settings tab")
        settingsTab.tap()
        pause(0.8)
        app.tabBars.buttons["Workspaces"].tap()
        XCTAssertTrue(plus.waitForExistence(timeout: 10), "\(look): the + after a tab round trip")
        pause(0.8)
        attach(app, "compose-dimmed-3-linked-\(look)")
        // Linked, over a row too: on iOS 26.5 the list under the + took this tap and opened the row.
        // Its name before the tap: the element is a query of the list, gone if a page opens over it.
        let linkedRowID = rowUnder(plus, in: app)?.identifier
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: plus.frame.midX, dy: plus.frame.midY)).tap()
        let primary = app.descendants(matching: .any)["workspaces.new.primary"].firstMatch
        let panel = primary.waitForExistence(timeout: 5)
        pause(0.6)
        attach(app, "compose-dimmed-4-linked-panel-\(look)")
        if let linkedRowID {
            let linkedPage = app.descendants(matching: .any)["workspace.\(linkedRowID.replacingOccurrences(of: "workspace.row.", with: ""))"].firstMatch
            XCTAssertFalse(linkedPage.exists, "\(look): linked, the tap on + opened the row under it (\(linkedRowID))")
        }
        XCTAssertTrue(panel, "\(look): linked, the + opens its panel\n\(app.debugDescription)")
    }

    /// The list still takes a tap on the row under the + everywhere but on the + itself: beside
    /// it, and in the corner of its square that the round + leaves (linked, the update an hour off).
    @MainActor func testRowUnderThePlusStillOpensBesideIt() {
        // Beside the + (6 pt left of its square), and in the corner of its square that the round +
        // leaves (3 pt in: 35 pt from its middle, past its 28 pt radius).
        let spots: [(String, (CGRect) -> CGPoint)] = [
            ("beside", { CGPoint(x: $0.minX - 6, y: $0.midY) }),
            ("corner", { CGPoint(x: $0.minX + 3, y: $0.minY + 3) }),
        ]
        for (name, spot) in spots {
            let app = launch("light", updateAt: Date().addingTimeInterval(3600))
            let plus = app.descendants(matching: .any)["workspaces.new"].firstMatch
            XCTAssertTrue(plus.waitForExistence(timeout: 30), "\(name): the compose button")
            XCTAssertTrue(app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30), "\(name): the rows")
            pause(1)
            guard rowUnder(plus, in: app) != nil else {
                XCTFail("\(name): no workspace row under the + \(plus.frame)")
                app.terminate()
                continue
            }
            let target = spot(plus.frame)
            guard let row = row(at: target, in: app) else {
                XCTFail("\(name): no workspace row at \(target)")
                app.terminate()
                continue
            }
            // The row's name before the tap: the element is a query of the list, gone once its page opens.
            let rowID = row.identifier
            app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: target.x, dy: target.y)).tap()
            let wsID = rowID.replacingOccurrences(of: "workspace.row.", with: "")
            let opened = app.descendants(matching: .any)["workspace.\(wsID)"].firstMatch.waitForExistence(timeout: 5)
            attach(app, "compose-row-\(name)-plus")
            XCTAssertTrue(opened, "\(name): a tap on \(rowID) beside the + opens its workspace\n\(app.debugDescription)")
            XCTAssertFalse(app.descendants(matching: .any)["workspaces.new.primary"].firstMatch.exists,
                           "\(name): a tap beside the + opened the + instead")
            app.terminate()
        }
    }

    /// The workspace row whose frame holds `point`.
    @MainActor
    private func row(at point: CGPoint, in app: XCUIApplication) -> XCUIElement? {
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.'"))
        for i in 0..<rows.count {
            let row = rows.element(boundBy: i)
            if row.exists, row.frame.contains(point) { return row }
        }
        return nil
    }

    /// The workspace row whose frame holds the +'s middle; the list scrolls a little at a time until one does.
    @MainActor
    private func rowUnder(_ plus: XCUIElement, in app: XCUIApplication) -> XCUIElement? {
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.'"))
        for attempt in 0..<4 {
            let center = CGPoint(x: plus.frame.midX, y: plus.frame.midY)
            for i in 0..<rows.count {
                let row = rows.element(boundBy: i)
                if row.exists, row.frame.contains(center) { return row }
            }
            if attempt < 3 {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.6))
                start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.45)))
                pause(0.8)
            }
        }
        return nil
    }

    @MainActor
    private func launch(_ look: String, updateAt: Date? = nil) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEMO_UPDATE_SECONDS"] = "\(Self.updateSeconds)"
        if let updateAt { app.launchEnvironment["CMUX_MOBILE_DEMO_UPDATE_AT"] = "\(updateAt.timeIntervalSince1970)" }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look, "-cmux-mobile-demo", "updating-workspaces-unlinked"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        // The space chooser, when the mock account asks (its first row, Personal).
        let choose = app.scrollViews["setup.teams.choose"]
        if choose.waitForExistence(timeout: 4) { choose.buttons.element(boundBy: 0).tap() }
        return app
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "pause")], timeout: seconds)
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attachNote(_ name: String, _ text: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
