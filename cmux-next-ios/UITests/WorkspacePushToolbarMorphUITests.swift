import XCTest

/// Aziz, 2026-12-06: Mail's and Conductor's toolbars morph from one screen into the next on a push
/// ("the toolbar transitions beautifully as we move from one screen to another"). A pushed workspace
/// now keeps the system navigation bar, so UIKit morphs the Workspaces list's items (the sidebar
/// button, the filter and New Workspace) into the page's Back and Tabs and back again.
///
/// The test walks list -> workspace -> grid -> page -> list, checks the bar is the system's at every
/// step (one Back in the bar, the kit drawing none of its own), that the strip under the bar still
/// takes a tap, and attaches a frame at each step (mid-push and mid-pop too). Each check prints a
/// `CMUX_PUSH_MORPH` line.
final class WorkspacePushToolbarMorphUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    private func launch(_ look: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmuxMobile.settings.appearance", look,
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore",
                                "-cmux-mobile-term-no-intro"]
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    /// The navigation bar's Back (the system's: the bar's first button on a pushed page).
    @MainActor
    private func systemBack(_ app: XCUIApplication) -> XCUIElement {
        app.navigationBars.buttons.element(boundBy: 0)
    }

    @MainActor
    func testWorkspacePushMorphsTheNavigationBarDark() { walk("dark") }

    @MainActor
    func testWorkspacePushMorphsTheNavigationBarLight() { walk("light") }

    @MainActor
    private func walk(_ look: String) {
        let app = launch(look)
        for workspace in ["ws-cmux", "ws-web"] {
            let step = "\(look)-\(workspace)"
            let row = app.buttons["workspace.row.\(workspace)"]
            XCTAssertTrue(row.waitForExistence(timeout: 20), "\(step): row\n\(app.debugDescription)")
            attach(app, "\(step)-1-list")
            row.tap()
            // Mid-push: the bar's items are on their way from the list's to the page's.
            attach(app, "\(step)-2-push")
            let page = app.descendants(matching: .any)["workspace.\(workspace)"]
            XCTAssertTrue(page.waitForExistence(timeout: 15), "\(step): workspace not shown")
            let tabs = app.navigationBars.buttons["workspace.tabs"]
            XCTAssertTrue(tabs.waitForExistence(timeout: 10), "\(step): no Tabs in the navigation bar\n\(app.debugDescription)")
            let back = systemBack(app)
            print("CMUX_PUSH_MORPH \(step) page: bar back=\(back.exists ? back.label : "none") tabs=\(tabs.exists)")
            XCTAssertTrue(back.exists && back.isHittable, "\(step): no system Back")
            // The kit draws no Back or Tabs of its own under the bar's.
            let kitBacks = app.buttons.matching(NSPredicate(format: "label == 'Back' AND NOT (identifier == 'BackButton')"))
                .allElementsBoundByIndex.filter { $0.isHittable && $0.frame.minY < 140 && $0.frame.minX < 80 }
            XCTAssertLessThanOrEqual(kitBacks.count, 1, "\(step): a second Back under the bar's")
            attach(app, "\(step)-3-page")

            // The strip under the bar still takes a touch: a tap on a neighbour chip, by its point on
            // screen (a raw touch, which the navigation bar over it would swallow), makes it the tab.
            let chips = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            let bar = app.navigationBars.firstMatch
            let marker = app.descendants(matching: .any)["workspace.navPassThrough"]
            print("CMUX_PUSH_MORPH \(step) bar=\(bar.exists ? "\(bar.frame)" : "none") chips=\(chips.map { "\($0.identifier)@\($0.frame) sel=\($0.isSelected)" })")
            let active = chips.first { $0.isSelected }
            let neighbour = chips.first { !$0.isSelected && $0.frame.minX > (active?.frame.maxX ?? 0) && $0.frame.maxX < app.frame.maxX - 60 }
            XCTAssertNotNil(active, "\(step): no active strip chip\n\(app.debugDescription)")
            if let neighbour {
                let id = neighbour.identifier
                let frame = neighbour.frame
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY)).tap()
                let chosen = app.descendants(matching: .any)[id]
                let moved = NSPredicate(format: "isSelected == true")
                let reached = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: moved, object: chosen)], timeout: 5) == .completed
                print("CMUX_PUSH_MORPH \(step) strip tap \(id) at \(frame): \(reached ? "selected" : "NOT SELECTED") pass-through \(marker.exists ? (marker.value as? String ?? "?") : "no marker")")
                attach(app, "\(step)-4-strip-tap")
                XCTAssertTrue(reached, "\(step): a tap on the strip under the bar did not reach it (\(marker.value as? String ?? "no marker"))")
            } else {
                print("CMUX_PUSH_MORPH \(step) strip: no neighbour chip on screen")
            }

            // Tabs opens the grid; the bar keeps Back, with the workspace as its title.
            tabs.tap()
            let gridTitle = app.navigationBars.staticTexts.matching(NSPredicate(format: "label CONTAINS[c] %@", workspace == "ws-cmux" ? "cmux" : "")).firstMatch
            _ = gridTitle.waitForExistence(timeout: 8)
            attach(app, "\(step)-5-grid")
            print("CMUX_PUSH_MORPH \(step) grid: back=\(systemBack(app).exists) title=\(gridTitle.exists ? gridTitle.label : "none")")
            XCTAssertTrue(systemBack(app).exists, "\(step): the grid lost Back")

            // Back from the grid leaves the workspace (as the old grid header's Back did).
            systemBack(app).tap()
            attach(app, "\(step)-6-pop")
            let home = app.buttons["workspace.row.\(workspace)"].waitForExistence(timeout: 10)
            print("CMUX_PUSH_MORPH \(step) back: \(home ? "workspaces" : "STILL IN WORKSPACE")")
            XCTAssertTrue(home, "\(step): Back did not reach Workspaces")
            // The list's own bar is back (its New Workspace item), not left hidden or half-morphed.
            XCTAssertTrue(app.navigationBars.firstMatch.waitForExistence(timeout: 5), "\(step): the list has no bar")
            attach(app, "\(step)-7-list-again")
        }
    }
}
