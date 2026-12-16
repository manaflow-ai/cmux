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

        @discardableResult func capture(_ name: String) -> XCUIScreenshot {
            let screen = XCUIScreen.main.screenshot()
            let shot = XCTAttachment(screenshot: screen)
            shot.name = "workspaces-\(look)-\(name)"
            shot.lifetime = .keepAlways
            add(shot)
            return screen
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
                let shot = XCUIScreen.main.screenshot().image.size
                print("ROTATION-DIAG asked=\(orientation.rawValue) device=\(device.orientation.rawValue) window=\(window) appFrame=\(app.frame) screenshot=\(shot) os=\(UIDevice.current.systemVersion)")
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
            let firstFrame = card.frame
            let nextFrame = next.frame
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
            XCTAssertFalse(next.isSelected)
            capture("selection-one")
            next.tap()
            XCTAssertTrue(next.wait(for: \.isSelected, toEqual: true, timeout: 5))
            XCTAssertTrue(card.isSelected)
            XCTAssertEqual(card.frame, firstFrame)
            XCTAssertEqual(next.frame, nextFrame)
            let selected = capture("selection")
            checkSelection(selected, cards: [firstFrame, nextFrame], screenWidth: app.frame.width)
            device.orientation = .landscapeLeft
            ready(finish)
            XCTAssertTrue(card.isSelected && next.isSelected)
            XCTAssertEqual(finish.frame.midY, teams.frame.midY, accuracy: 2)
            capture("selection-landscape")
            next.tap()
            XCTAssertTrue(next.wait(for: \.isSelected, toEqual: false, timeout: 5))
            XCTAssertTrue(card.isSelected)
            capture("selection-removed")
            device.orientation = .portrait
            ready(finish)
            tapCheckmark(finish)
            ready(done)
            XCTAssertFalse(card.isSelected)
            capture("selection-finished")
        }
        tapCheckmark(done)
        ready(tabs)
        XCTAssertTrue(workspace.exists)
        capture("restored")
        if isPad {
            // Open the terminal from the grid. Its neighbor can be off the edge of the strip on mini.
            tabs.tap()
            ready(done)
            let cards = app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'"))
            let terminal = cards.element(boundBy: 1)
            ready(terminal)
            terminal.tap()
            ready(tabs)
            let shell = app.buttons["tabs.strip.chip.t-zsh"].firstMatch
            XCTAssertTrue(shell.wait(for: \.isSelected, toEqual: true, timeout: 10))
            ready(toggle)
            let darkPage = capture("terminal")
            checkGlass(darkPage, controls: [toggle, tabs], screenWidth: app.frame.width, dark: true)
            tabs.tap()
            ready(more)
            ready(done)
            checkGlass(capture("terminal-grid"), controls: [toggle, more], screenWidth: app.frame.width, dark: look == "dark")
            let chat = cards.firstMatch
            ready(chat)
            chat.tap()
            ready(tabs)
            ready(toggle)
            checkGlass(capture("chat-again"), controls: [toggle, tabs], screenWidth: app.frame.width, dark: look == "dark")
        }
        if !isPad, !toggle.exists {
            let window = app.windows.firstMatch
            let edge = window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            edge.press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)))
            ready(row)
            capture("back")
        }
    }

    /// Sample the glass and symbol separately. In a light window, dark symbols on pale circles
    /// used to flank the dark active chip over a black terminal. The grid must switch back.
    @MainActor
    private func checkGlass(_ shot: XCUIScreenshot, controls: [XCUIElement], screenWidth: CGFloat, dark: Bool) {
        let pixels = RowPixels(shot.image)
        let scale = CGFloat(pixels.width) / screenWidth
        for control in controls {
            let frame = control.frame
            let x = Int((frame.midX * scale).rounded())
            let y = Int((frame.midY * scale).rounded())
            let radius = Int(13 * scale)
            var samples: [Double] = []
            for row in (y - radius)...(y + radius) {
                for column in (x - radius)...(x + radius) {
                    samples.append(pixels.luma(column, row))
                }
            }
            samples.sort()
            let background = samples[samples.count / 2]
            let label = "\(control.identifier) at \(frame), median \(background)"
            if dark {
                XCTAssertLessThan(background, 100, label)
                XCTAssertGreaterThan(samples.last ?? 0, 175, label)
            } else {
                XCTAssertGreaterThan(background, 155, label)
                XCTAssertLessThan(samples.first ?? 255, 85, label)
            }
        }
    }

    /// The interaction frames can stay correct even when a trailing-aligned
    /// outline is shifted into the sidebar. Check the rendered edges too.
    @MainActor
    private func checkSelection(_ shot: XCUIScreenshot, cards: [CGRect], screenWidth: CGFloat) {
        let pixels = RowPixels(shot.image)
        let scale = CGFloat(pixels.width) / screenWidth
        func blue(_ x: CGFloat, _ y: CGFloat) -> Bool {
            let i = (Int(y * scale) * pixels.width + Int(x * scale)) * 4
            guard i >= 0, i + 2 < pixels.data.count else { return false }
            let b = Int(pixels.data[i + 2])
            return b - Int(pixels.data[i]) > 100 && b - Int(pixels.data[i + 1]) > 55
        }
        for frame in cards {
            // Safari's 3 pt stroke sits immediately outside both sides.
            let y = frame.minY + 48
            for edge in [frame.minX, frame.maxX] {
                let direction: CGFloat = edge == frame.minX ? -1 : 1
                XCTAssertTrue(blue(edge + direction * 1.5, y), "Missing ring at \(edge), \(y)")
                XCTAssertFalse(blue(edge + direction * 4.5, y), "Ring crosses the gutter at \(edge), \(y)")
            }
            // Four points of clear space above and beside the 22 pt circle.
            let x = frame.maxX - 15
            XCTAssertFalse(blue(x, frame.minY + 2))
            XCTAssertTrue(blue(x, frame.minY + 6))
            XCTAssertFalse(blue(frame.maxX - 2, frame.minY + 15))
            XCTAssertTrue(blue(frame.maxX - 6, frame.minY + 15))
        }
    }
}
