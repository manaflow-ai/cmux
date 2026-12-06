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
    private func launch(faults: String = "", env: [String: String] = [:], args: [String] = []) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if !faults.isEmpty { app.launchEnvironment["CMUX_MOBILE_FAULTS"] = faults }
        for (k, v) in env { app.launchEnvironment[k] = v }
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore", "-cmux-mobile-tab", "workspaces"] + args
        app.launch()
        pickTeamIfAsked(app)
        _ = app.buttons["workspace.row.ws-infra"].waitForExistence(timeout: 30)
        return app
    }

    @MainActor
    private func menuItem(_ app: XCUIApplication, _ title: String, _ name: String) {
        _ = C.tap(app.buttons["Page Menu"].firstMatch, "Page Menu")
        C.pause(1.2)
        _ = C.tap(app.buttons[title].firstMatch, title)
        C.pause(2.5)
        dump(app, name)
    }

    @MainActor
    func test_0_probe_chat() {
        var app = launch(faults: "chat.history=seqs")
        dump(app, "a1-list")
        _ = C.tap(app.buttons["workspace.row.ws-infra"], "ws-infra")
        C.pause(4)
        dump(app, "a2-chat")
        _ = C.tap(app.buttons["Page Menu"].firstMatch, "Page Menu")
        C.pause(1.5)
        dump(app, "a3-pagemenu")
        app.terminate()

        for (title, name) in [("Session Info", "a4-info"), ("Subagents", "a5-subagents"), ("Checkpoints", "a6-checkpoints"),
                              ("Continue in…", "a7-handoff"), ("Copy…", "a8-copy"), ("Find in Chat…", "a9-find")] {
            app = launch(faults: "chat.history=seqs")
            _ = C.tap(app.buttons["workspace.row.ws-infra"], "ws-infra")
            C.pause(3)
            menuItem(app, title, name)
            app.terminate()
        }

        app = launch(faults: "chat.history=seqs")
        _ = C.tap(app.buttons["workspace.row.ws-infra"], "ws-infra")
        C.pause(3)
        let bar = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
        _ = C.tap(bar, "composer bar")
        C.pause(1.5)
        dump(app, "b1-composer")
        _ = C.tap(app.buttons["Add"].firstMatch, "Add")
        C.pause(1.5)
        dump(app, "b2-add")
        app.terminate()

        app = launch(faults: "chat.history=seqs")
        _ = C.tap(app.buttons["workspace.row.ws-infra"], "ws-infra")
        C.pause(3)
        _ = C.tap(app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch, "composer bar")
        C.pause(1.5)
        app.typeText("/")
        C.pause(1.5)
        dump(app, "b3-slash")
        app.terminate()

        // Search Agent Chats.
        app = launch(faults: "chats.list=refreshing")
        _ = C.tap(app.buttons["workspace.row.ws-infra"], "ws-infra")
        C.pause(3)
        menuItem(app, "Search Agent Chats", "c1-agentchats")
        app.terminate()
    }

    @MainActor
    func test_0_probe_other() {
        var app = launch()
        _ = C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux")
        C.pause(2)
        dump(app, "d1-cmux")
        _ = C.tap(app.buttons["Tabs"].firstMatch, "Tabs")
        C.pause(2)
        dump(app, "d2-tabs")
        _ = C.tap(app.buttons["New"].firstMatch, "New")
        C.pause(1.5)
        dump(app, "d3-new")
        app.terminate()

        app = launch(args: ["-cmux-mobile-fresh-task-setup"])
        _ = C.tap(C.any(app, "workspaces.newTask"), "New Task")
        C.pause(2)
        let next = app.buttons["Continue"].firstMatch
        if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
        dump(app, "e1-newtask")
        _ = C.tap(C.any(app, "taskComposer.addPhotos"), "photos")
        C.pause(2.5)
        dump(app, "e2-photos")
        app.terminate()

        app = launch(env: ["CMUX_MOBILE_MOCK_TERMINAL_AGENTS": "1", "CMUX_MOBILE_VOICE_MODE_DEMO": "1"],
                     args: ["-devswitch.features.voice", "on"])
        dump(app, "f1-list")
        _ = C.tap(app.buttons["workspace.row.ws-term-codex"], "ws-term-codex")
        C.pause(3)
        dump(app, "f2-term")
        app.terminate()

        app = launch(args: ["-devswitch.features.feed", "on"])
        dump(app, "g1-feedlist")
        _ = C.tabBar(app, "Feed")
        C.pause(3)
        dump(app, "g2-feed")
        app.terminate()
    }
}
