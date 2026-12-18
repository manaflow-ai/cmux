import XCTest

/// The line under the open tab's title in the page's strip (`WorkspaceSubtitle`, Aziz
/// 2026-12-18): led by the workspace's name, it says which agents need the person and which work, the Mac and the tab count, and it
/// follows the workspace live, with no navigation; a Mac offline is said after the 10 s quiet bound. The `ws-subtitle-*` demos open the cmux workspace's
/// first tab in each state (DemoDriver+WorkspaceSubtitle).
final class WorkspaceSubtitleUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    func testAgentsFirstLine() {
        let app = launch("ws-subtitle-agents")
        defer { app.terminate() }
        let subtitle = app.descendants(matching: .any)["workspace.subtitle"].firstMatch
        expect(subtitle, "label == %@", argument: "cmux · 1 waiting · 2 working · Aziz's Mac Studio · 4 tabs", "the agents-first line")
        attach(app, "agents")
    }

    @MainActor
    func testEachPrototypeLine() {
        for (style, line) in [("place", "cmux · 1 waiting · Aziz's Mac Studio · feat-cmux-next-ios · 4 tabs"),
                              ("counts", "cmux · 4 tabs · 3 agents"),
                              ("plain", "cmux · Aziz's Mac Studio · 4 tabs")] {
            let app = launch("ws-subtitle-agents", switchValue: style)
            let subtitle = app.descendants(matching: .any)["workspace.subtitle"].firstMatch
            expect(subtitle, "label == %@", argument: line, "the \(style) line")
            attach(app, "style-\(style)")
            app.terminate()
        }
    }

    @MainActor
    func testLineFollowsTheWorkspaceLive() {
        let app = launch("ws-subtitle-live")
        defer { app.terminate() }
        let subtitle = app.descendants(matching: .any)["workspace.subtitle"].firstMatch
        expect(subtitle, "label == %@", argument: "cmux · Aziz's Mac Studio · 3 tabs", "quiet at first")
        attach(app, "live-1-quiet")
        expect(subtitle, "label == %@", argument: "cmux · Aziz's Mac Studio · 4 tabs", "a tab opened on the Mac")
        expect(subtitle, "label BEGINSWITH 'cmux · 1 working'", "an agent started working")
        expect(subtitle, "label BEGINSWITH 'cmux · 1 waiting · 1 working'", "an agent waits")
        attach(app, "live-2-waiting")
        // Said once the Mac has been offline for the quiet bound (10 s).
        expect(subtitle, "label BEGINSWITH %@", argument: "cmux · Aziz's Mac Studio offline", "the Mac went offline")
        attach(app, "live-3-offline")
        expect(subtitle, "label == %@", argument: "cmux · 1 waiting · 1 working · Aziz's Mac Studio · 4 tabs", "the Mac came back")
    }

    @MainActor
    /// Always names the style: a launch-argument switch is stored in the app's defaults, so a test
    /// that left `plain` behind would otherwise decide the next test's line.
    private func launch(_ scene: String, switchValue: String = "status") -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-demo", scene]
        app.launchArguments += ["-devswitch.workspace.subtitle", switchValue]
        app.launch()
        return app
    }

    @MainActor
    private func expect(_ element: XCUIElement, _ format: String, argument: String? = nil, _ message: String) {
        let predicate = argument.map { NSPredicate(format: format, $0) } ?? NSPredicate(format: format)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        if XCTWaiter().wait(for: [expectation], timeout: 20) != .completed {
            let app = XCUIApplication()
            attach(app, "FAIL-\(message)")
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
