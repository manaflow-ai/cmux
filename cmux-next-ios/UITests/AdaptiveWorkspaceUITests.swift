import XCTest

/// Walk the same workspace in the full-size iPad split, on Duo and in a phone stack.
/// Measure the real system items as well as the strip that draws between them.
final class AdaptiveWorkspaceUITests: XCTestCase {
    override func setUp() { continueAfterFailure = false }

    @MainActor func testLight() throws { try walk("light") }
    @MainActor func testDark() throws { try walk("dark") }

    @MainActor
    private func walk(_ look: String) throws {
        let device = XCUIDevice.shared
        let oldAppearance = device.appearance
        let oldOrientation = device.orientation
        defer {
            device.orientation = oldOrientation
            device.appearance = oldAppearance
        }
        device.orientation = .portrait
        device.appearance = look == "dark" ? .dark : .light
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let app = XCUIApplication()
        // Simulate remounting the split with a hidden list after closing the last
        // page in a compact window. With no detail, a row must be tappable.
        if isPad { app.launchArguments.append("-cmux-mobile-workspaces-list-hidden") }
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                                "-cmuxMobile.settings.appearance", look, "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-term-no-intro"]
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()

        func capture(_ name: String) {
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "workspaces-\(look)-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
        }
        func ready(_ item: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(item.wait(for: \.isHittable, toEqual: true, timeout: 15),
                          "\(item) must take a tap\n\(app.debugDescription)", file: file, line: line)
        }
        func tapCheckmark(_ button: XCUIElement) {
            // A glass container can report its entire row as Done's frame.
            // Tap the trailing checkmark, as TerminalNarrowGridUITests does.
            let rect = button.frame
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: rect.maxX - rect.height / 2, dy: rect.midY)).tap()
        }
        let row = app.buttons["workspace.row.ws-cmux"]
        let toggle = app.buttons["workspace.sidebarToggle"]
        let tabs = app.buttons["workspace.tabs"]
        let teams = app.buttons["Teams"].firstMatch
        let workspace = app.descendants(matching: .any)["workspace.ws-cmux"].firstMatch
        ready(row)
        capture("list")
        row.tap()
        XCTAssertTrue(workspace.waitForExistence(timeout: 15), app.debugDescription)
        ready(tabs)
        capture("page")

        if isPad {
            ready(toggle)
            ready(row)
            toggle.tap()
            XCTAssertTrue(row.wait(for: \.isHittable, toEqual: false, timeout: 10))
            ready(toggle)
            capture("detail-only")
            toggle.tap()
            ready(row)
            for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
                device.orientation = orientation
                ready(row)
                ready(tabs)
                ready(toggle)
                ready(teams)
                let window = app.windows.firstMatch.frame
                XCTAssertEqual(window.width > window.height, orientation.isLandscape)
                XCTAssertTrue(workspace.exists)
                capture(orientation.isLandscape ? "landscape" : "portrait")
                let chips = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'"))
                let active = try XCTUnwrap(chips.allElementsBoundByIndex.first { $0.isSelected }, app.debugDescription)
                XCTAssertLessThanOrEqual(teams.frame.maxX, toggle.frame.minX)
                XCTAssertLessThanOrEqual(toggle.frame.maxX, active.frame.minX)
                XCTAssertLessThanOrEqual(active.frame.maxX, tabs.frame.minX)
                for control in [toggle, active, tabs] {
                    XCTAssertEqual(control.frame.midY, teams.frame.midY, accuracy: 2, "\(control.frame) vs Teams \(teams.frame)")
                }
            }
        } else if !toggle.exists {
            XCTAssertFalse(row.isHittable)
        }

        tabs.tap()
        let title = app.staticTexts["workspace.grid.title"].firstMatch
        let more = app.buttons["tabs.overview.more"].firstMatch
        let done = app.buttons["tabs.overview.done"].firstMatch
        ready(more)
        ready(done)
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        capture("grid")
        if isPad {
            ready(toggle)
            XCTAssertEqual(more.frame.midY, teams.frame.midY, accuracy: 2)
            XCTAssertEqual(toggle.frame.midY, teams.frame.midY, accuracy: 2)
            let cards = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
            let card = cards.firstMatch
            ready(card)
            let next = cards.element(boundBy: 1)
            ready(next)
            // A scaled preview used to expose the full page, crossing the sidebar
            // and its neighbor even though the visible cards did not overlap.
            XCTAssertGreaterThanOrEqual(card.frame.minX, row.frame.maxX)
            XCTAssertLessThanOrEqual(card.frame.maxX, next.frame.minX)
            XCTAssertLessThanOrEqual(next.frame.maxX, app.windows.firstMatch.frame.maxX)
            card.press(forDuration: 0.9)
            let select = app.buttons["Select Tabs"].firstMatch
            ready(select)
            capture("menu")
            select.tap()
            let finish = app.buttons["Done"].firstMatch
            ready(finish)
            XCTAssertTrue(title.waitForNonExistence(timeout: 5))
            XCTAssertEqual(finish.frame.midY, teams.frame.midY, accuracy: 2)
            XCTAssertTrue(card.wait(for: \.isSelected, toEqual: true, timeout: 5))
            next.tap()
            XCTAssertTrue(next.wait(for: \.isSelected, toEqual: true, timeout: 5))
            capture("selection")
            tapCheckmark(finish)
            ready(done)
        }
        tapCheckmark(done)
        ready(tabs)
        XCTAssertTrue(workspace.exists)
        capture("restored")
        if !isPad, !toggle.exists {
            let window = app.windows.firstMatch
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            edge.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
            ready(row)
            capture("back")
        }
    }
}
