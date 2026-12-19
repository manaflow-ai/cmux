import XCTest

/// The workspace's name under the open tab's title in the page's strip (`WorkspaceStripName`, Aziz
/// 2026-12-18: the workspace's and the tab's titles shown all the time). It follows a rename on the Mac
/// with no navigation. The `ws-subtitle-*` demos open the cmux workspace's first tab
/// (DemoDriver+WorkspaceSubtitle).
final class WorkspaceSubtitleUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testTheWorkspaceNameShowsUnderTheTabTitle() {
        let app = launch("ws-subtitle-quiet")
        defer { app.terminate() }
        let subtitle = app.descendants(matching: .any)["workspace.subtitle"].firstMatch
        expect(subtitle, "label == %@", argument: "cmux", "the workspace's name")
        // The chip's own label stays the tab's title: the name is an element of its own.
        let chip = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'"))
            .matching(NSPredicate(format: "selected == true")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "the middle chip")
        XCTAssertFalse(chip.label.contains("cmux"), "the chip's label is the tab's title alone: \(chip.label)")
        attach(app, "name")
    }

    @MainActor
    func testAShortTabTitleLeavesTheNameRoom() {
        let app = launch("ws-subtitle-short-tab")
        defer { app.terminate() }
        let subtitle = app.descendants(matching: .any)["workspace.subtitle"].firstMatch
        expect(subtitle, "label == %@", argument: "cmux", "the workspace's name under a short title")
        // The name truncates in the chip's own width: the chip stays as narrow as "zsh" needs, so the
        // next tab still shows left of the held New Tab chip, where a tap reaches it.
        let chips = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'"))
        let chip = chips.matching(NSPredicate(format: "selected == true")).firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10), "the middle chip")
        XCTAssertEqual(chip.label, "zsh")
        XCTAssertLessThan(chip.frame.width, 120, "the name does not widen the chip")
        XCTAssertLessThanOrEqual(subtitle.frame.width, chip.frame.width, "the name fits in the chip")
        let newTab = app.descendants(matching: .any)["tabs.strip.new"].firstMatch
        let next = chips.matching(NSPredicate(format: "value BEGINSWITH '1 to the right'")).firstMatch
        if newTab.exists, next.exists {
            XCTAssertGreaterThanOrEqual(newTab.frame.minX - next.frame.minX, 24, "the next tab shows left of New Tab")
        }
        attach(app, "short-tab")
    }

    @MainActor
    func testTheNameFollowsARename() {
        let app = launch("ws-subtitle-live")
        defer { app.terminate() }
        let subtitle = app.descendants(matching: .any)["workspace.subtitle"].firstMatch
        expect(subtitle, "label == %@", argument: "cmux", "the name at first")
        expect(subtitle, "label == %@", argument: "cmux renamed", "the workspace renamed on the Mac")
        attach(app, "renamed")
    }

    @MainActor
    private func launch(_ scene: String) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-demo", scene]
        app.launch()
        return app
    }

    @MainActor
    private func expect(_ element: XCUIElement, _ format: String, argument: String, _ message: String) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format, argument), object: element)
        if XCTWaiter().wait(for: [expectation], timeout: 20) != .completed {
            attach(XCUIApplication(), "FAIL-\(message)")
            XCTFail("\(message): got \"\(element.exists ? element.label : "<none>")\"")
        }
    }

    @MainActor
    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
