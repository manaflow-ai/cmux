import XCTest

/// In-action states, lane `chat`: agent chat, Agent Chats list, agent chooser, New Task, terminal voice.
final class InActionChatCaptureUITests: InActionCaptureCase {
    @MainActor
    private func dump(_ app: XCUIApplication, _ name: String) {
        let text = XCTAttachment(string: app.debugDescription)
        text.name = "probe-tree-\(name)"
        text.lifetime = .keepAlways
        add(text)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "probe-shot-\(name)"
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func test_0_probe() {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_FAULTS"] = "chats.list=refreshing,chat.history=seqs"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces"]
        app.launch()
        pickTeamIfAsked(app)
        _ = app.buttons["workspace.row.ws-infra"].waitForExistence(timeout: 30)
        dump(app, "1-list")
        _ = C.tap(app.buttons["workspace.row.ws-infra"], "ws-infra")
        C.pause(4)
        dump(app, "2-chat")
        _ = C.tap(app.buttons["Page Menu"].firstMatch, "Page Menu")
        C.pause(1.5)
        dump(app, "3-pagemenu")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.05)).tap()
        C.pause(1)
        let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
        if bar.waitForExistence(timeout: 5) { _ = C.tap(bar, "composer bar") }
        C.pause(1.5)
        dump(app, "4-composer")
        app.terminate()
        // Tabs > New
        app.launch()
        pickTeamIfAsked(app)
        _ = C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux")
        C.pause(2)
        _ = C.tap(app.buttons["Tabs"].firstMatch, "Tabs")
        C.pause(2)
        dump(app, "5-tabs")
        _ = C.tap(app.buttons["New"].firstMatch, "New")
        C.pause(1.5)
        dump(app, "6-new")
        app.terminate()
    }
}
