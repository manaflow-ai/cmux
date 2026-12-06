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

    // MARK: - Reach helpers (each returns nil on success, else why not)

    private static let list = ["-cmux-mobile-tab", "workspaces"]
    private typealias S = InActionChatCaptureUITests

    @MainActor
    private static func openWorkspace(_ app: XCUIApplication, _ id: String = "ws-infra", settle: Double = 2.5) -> String? {
        C.steps([{ C.tap(app.buttons["workspace.row.\(id)"], id, timeout: 30) }, { C.pause(settle); return nil }])
    }

    /// The page menu's item `title` (a prefix: "Subagents (3)").
    @MainActor
    private static func menu(_ app: XCUIApplication, _ title: String) -> String? {
        let item = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        return C.steps([{ C.tap(app.buttons["Page Menu"].firstMatch, "Page Menu") }, { C.pause(1.0); return nil },
                        { C.tap(item, "menu item \(title)") }, { C.pause(1.2); return nil }])
    }

    /// The chat's composer, opened from its collapsed bar.
    @MainActor
    private static func composer(_ app: XCUIApplication) -> String? {
        let bar = C.any(app, "agentChat.composer.collapsed")
        if bar.waitForExistence(timeout: 10) { _ = C.tap(bar, "composer bar") }
        return app.keyboards.firstMatch.waitForExistence(timeout: 8) ? nil : "the composer's keyboard did not show"
    }

    @MainActor
    private static func send(_ app: XCUIApplication, _ text: String) -> String? {
        C.steps([{ composer(app) }, { app.typeText(text); C.pause(0.4); return nil },
                 { C.tap(app.buttons.matching(NSPredicate(format: "label == 'Send' AND NOT (identifier BEGINSWITH 'Return')")).firstMatch, "Send") }])
    }

    /// Back one page: an edge swipe (every pushed page goes back with it).
    @MainActor
    private static func back(_ app: XCUIApplication) -> String? {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)))
        C.pause(1.2)
        return nil
    }

    @MainActor
    private static func tapLabel(_ app: XCUIApplication, _ text: String, timeout: Double = 15) -> String? {
        C.tap(C.label(app, contains: text), "'\(text)'", timeout: timeout)
    }

    @MainActor
    private static func until(_ ok: @autoclosure () -> Bool, _ why: String, timeout: Double = 10) -> String? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if ok() { return nil }; C.pause(0.3) }
        return ok() ? nil : why
    }

    @MainActor
    private static func agentChats(_ app: XCUIApplication) -> String? {
        C.steps([{ openWorkspace(app) }, { menu(app, "Search Agent Chats") }])
    }

    /// Agent Chats, opened, its first page read, then opened again (the second read is the fault's).
    @MainActor
    private static func agentChatsAgain(_ app: XCUIApplication) -> String? {
        C.steps([{ agentChats(app) }, { C.wait(app.buttons["agentChats.row.mock-chat-0"].firstMatch, "the first page", timeout: 15) },
                 { back(app) }, { menu(app, "Search Agent Chats") }])
    }

    // New Task.
    @MainActor
    private static func openTask(_ app: XCUIApplication) -> String? {
        C.steps([
            { C.tap(C.any(app, "workspaces.newTask"), "New Task button", timeout: 30) },
            { C.any(app, "taskComposer.prompt").waitForExistence(timeout: 10) ? nil : "New Task did not open" },
            { let next = app.buttons["Continue"].firstMatch
              if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
              return nil },
        ])
    }

    @MainActor
    private static func taskAgents(_ app: XCUIApplication) -> String? {
        C.steps([{ openTask(app) }, { C.tap(C.any(app, "taskComposer.agents"), "Agents pill") }, { C.pause(1.0); return nil }])
    }

    @MainActor
    private static func taskBackToList(_ app: XCUIApplication) -> String? {
        let new = C.any(app, "workspaces.newTask")
        for _ in 0..<4 {
            if new.waitForExistence(timeout: 2), C.onScreen(new), new.isHittable { return nil }
            let tabBarFrame = app.tabBars.buttons["Workspaces"].exists ? app.tabBars.buttons["Workspaces"].frame : .null
            let chevron = app.buttons.matching(NSPredicate(format: "label == %@", "Workspaces")).allElementsBoundByIndex
                .first { $0.frame != tabBarFrame && $0.isHittable }
            if let chevron { chevron.tap() } else { _ = back(app) }
        }
        return new.waitForExistence(timeout: 3) ? nil : "could not get back to the Workspaces list"
    }

    /// New Agent Chat With… from a workspace's Tabs > New.
    @MainActor
    private static func chooser(_ app: XCUIApplication) -> String? {
        C.steps([{ openWorkspace(app, "ws-cmux", settle: 1.5) }, { C.tap(app.buttons["Tabs"].firstMatch, "Tabs") }, { C.pause(1.2); return nil },
                 { C.tap(app.buttons["New"].firstMatch, "New") }, { C.pause(1.0); return nil },
                 { C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'New Agent Chat With'")).firstMatch, "New Agent Chat With…") }])
    }

    // MARK: - Agent Chats (the Mac's chats, page menu > Search Agent Chats)

    @MainActor
    func test_1_agentChats() {
        run([
            Scene(id: "agent-chats-loading", args: S.list, faults: "chats.list=hang",
                  reach: { S.agentChats($0) }, expect: "Loading chats", hold: 1.0),
            Scene(id: "agent-chats-failed", args: S.list, faults: "chats.list=fail",
                  reach: { S.agentChats($0) }, expect: "Couldn't load chats"),
            Scene(id: "agent-chats-empty", args: S.list, faults: "chats.list=empty",
                  reach: { S.agentChats($0) }, expect: "No Agent Chats"),
            Scene(id: "agent-chats-updating", args: S.list, faults: "chats.list=refreshing",
                  reach: { S.agentChatsAgain($0) }, expectID: "agentChats.updating", timeout: 25, hold: 1.0),
            Scene(id: "agent-chats-reconnecting", args: S.list, faults: "chats.list=reconnecting",
                  reach: { S.agentChatsAgain($0) }, expectID: "agentChats.reconnecting", timeout: 30, hold: 1.0),
            Scene(id: "agent-chats-stale", args: S.list, faults: "chats.list=reconnecting",
                  reach: { S.agentChatsAgain($0) }, expectID: "agentChats.stale", timeout: 70, hold: 1.0),
            Scene(id: "agent-chats-refresh-alert", args: S.list, faults: "chats.list=refreshfail",
                  reach: { S.agentChatsAgain($0) }, expect: "Couldn't do that", hold: 0.8),
            Scene(id: "agent-chats-show-older-loading", args: S.list, faults: "chats.list=stall", reach: { app in
                let more = app.buttons["agentChats.more"]
                return C.steps([{ S.agentChats(app) }, { C.wait(app.buttons["agentChats.row.mock-chat-0"].firstMatch, "the first page") },
                                { for _ in 0..<12 where !(more.exists && more.isHittable) { app.swipeUp(velocity: .fast) }; return nil },
                                { C.tap(more, "Show Older Chats") },
                                { S.until(!more.isEnabled, "Show Older Chats did not start reading", timeout: 5) }])
            }, hold: 0.8),
            Scene(id: "agent-chats-pull", args: S.list, faults: "chats.list=pull", reach: { app in
                C.steps([{ S.agentChats(app) }, { C.wait(app.buttons["agentChats.row.mock-chat-0"].firstMatch, "the first page") },
                         { let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                           start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: 380)))
                           return nil }])
            }, hold: 1.0),
        ])
    }

    // MARK: - New Task

    @MainActor
    func test_2_newTask() {
        let fresh = S.list + ["-cmux-mobile-fresh-task-setup"]
        run([
            Scene(id: "task-agents-loading", args: fresh + ["-cmux-mobile-task-catalog", "slow"],
                  reach: { S.taskAgents($0) }, expect: "Loading agents", hold: 0.8),
            Scene(id: "task-agents-failed", args: fresh + ["-cmux-mobile-task-catalog", "failed"],
                  reach: { S.taskAgents($0) }, expect: "Couldn't load the agents"),
            Scene(id: "task-agents-none", args: fresh + ["-cmux-mobile-task-catalog", "empty"],
                  reach: { S.openTask($0) }, expect: "No agents"),
            Scene(id: "task-blocker", args: fresh + ["-cmux-mobile-no-agents"],
                  reach: { S.openTask($0) }, expectID: "taskComposer.blocker"),
            Scene(id: "task-refusal", args: fresh + ["-cmux-mobile-refuse-next-create"], reach: { app in
                C.steps([{ S.openTask(app) },
                         { let f = C.any(app, "taskComposer.prompt"); f.tap(); f.typeText("Fix the flaky upload test"); return nil },
                         { C.tap(C.any(app, "taskComposer.start"), "Start") }, { C.pause(3); return nil },
                         { S.taskBackToList(app) }, { S.openTask(app) }])
            }, expectID: "taskComposer.refusal"),
            Scene(id: "task-photo-loading", args: fresh, faults: "task.photos=hang", reach: { app in
                UIPasteboard.general.image = S.samplePhoto()
                let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
                return C.steps([{ S.openTask(app) }, { C.tap(C.any(app, "taskComposer.attach"), "attach") }, { C.pause(0.8); return nil },
                                { C.tap(C.any(app, "taskComposer.pastePhoto"), "Paste") },
                                { let allow = springboard.buttons["Allow Paste"].firstMatch
                                  if allow.waitForExistence(timeout: 4) { allow.tap() }
                                  return nil }, { C.pause(1.0); return nil }])
            }, hold: 0.6),
            Scene(id: "task-drafts-loading", args: fresh, env: ["CMUX_MOBILE_TASK_DRAFTS_ON_DISK": "4"], faults: "task.drafts=hang",
                  reach: { app in C.steps([{ S.openTask(app) }, { C.tap(C.any(app, "taskComposer.drafts"), "Drafts") }]) },
                  expect: "Loading drafts", hold: 0.8),
            Scene(id: "task-drafts-empty", args: fresh,
                  reach: { app in C.steps([{ S.openTask(app) }, { C.tap(C.any(app, "taskComposer.drafts"), "Drafts") }]) },
                  expectID: "taskComposer.drafts.empty"),
        ])
    }

    /// A photo to paste: a plain gradient, made here.
    static func samplePhoto() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 600, height: 400)).image { ctx in
            UIColor.systemTeal.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 400))
            UIColor.systemIndigo.setFill(); ctx.fill(CGRect(x: 0, y: 200, width: 600, height: 200))
        }
    }

    // MARK: - Agent chooser, terminal voice, a chat opened before the workspaces came

    @MainActor
    func test_3_chooserVoiceDestination() {
        run([
            Scene(id: "agent-chooser-loading", args: S.list + ["-cmux-mobile-task-catalog", "slow"],
                  reach: { S.chooser($0) }, expect: "Loading agents", hold: 0.8),
            Scene(id: "agent-chooser-failed", args: S.list + ["-cmux-mobile-task-catalog", "failed"],
                  reach: { S.chooser($0) }, expect: "Couldn't load the agents"),
            Scene(id: "voice-not-sent", args: S.list + ["-devswitch.features.voice", "on"],
                  env: ["CMUX_MOBILE_MOCK_TERMINAL_AGENTS": "1", "CMUX_MOBILE_VOICE_MODE_DEMO": "1",
                        "CMUX_MOBILE_VOICE_MODE_DEMO_PROMPT": "Run the tests again and tell me what failed."],
                  faults: "terminal.link=offline", reach: { app in
                C.steps([{ S.openWorkspace(app, "ws-term-codex", settle: 3) },
                         { C.tap(app.buttons["terminal.composer.voice"].firstMatch, "terminal voice button") }])
            }, expect: "Not sent", timeout: 40, hold: 0.6),
            Scene(id: "agentchat-destination-loading", args: ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on"],
                  faults: "team.data=hang", reach: { app in
                let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] 'Claude'")).firstMatch
                return C.steps([{ C.pause(2); return nil }, { C.tap(row, "a Feed row") }])
            }, expectID: "agentChat.destination.loading", hold: 0.8),
        ])
    }

    // MARK: - Agent chat: opening and its link

    @MainActor
    func test_4_chatOpen() {
        run([
            Scene(id: "agentchat-loading-history", args: S.list, faults: "chat.history=hang",
                  reach: { S.openWorkspace($0, settle: 0.5) }, expectID: "agentChat.loadingHistory", hold: 1.0),
            Scene(id: "agentchat-starting", args: S.list, faults: "chat.history=starting",
                  reach: { S.openWorkspace($0, settle: 0.5) }, expect: "Starting Claude", hold: 1.0),
            Scene(id: "agentchat-connecting-empty", args: S.list, faults: "chat.history=offline",
                  reach: { S.openWorkspace($0, settle: 0.5) }, expect: "Connecting to", timeout: 25, hold: 1.0),
            Scene(id: "agentchat-toast-connecting", args: S.list, faults: "chat.link=drop",
                  reach: { S.openWorkspace($0) }, expect: "Connecting to", timeout: 25, hold: 1.0),
            Scene(id: "agentchat-toast-updating", args: S.list, faults: "chat.history=catchup",
                  reach: { S.openWorkspace($0) }, expect: "Updating", timeout: 25, hold: 1.0),
            Scene(id: "agentchat-client-error-toast", args: S.list, faults: "chat.history=catchup-error",
                  reach: { S.openWorkspace($0) }, expect: "Can't reach your Mac", hold: 0.6),
            Scene(id: "agentchat-model-picker-loading", args: S.list, faults: "chat.history=none,chat.picker=hang",
                  reach: { S.openWorkspace($0) }, expect: "Loading", hold: 0.6),
            Scene(id: "agentchat-camera-unavailable", args: S.list, reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.composer(app) }, { C.tap(app.buttons["Add"].firstMatch, "Add") }])
            }, expect: "No camera", hold: 0.6),
        ])
    }

    // MARK: - Agent chat: a sent prompt and its turn

    @MainActor
    func test_5_chatSend() {
        let slow = ["CMUX_MOBILE_MOCK_AGENT_WAIT_SECONDS": "60"]
        run([
            Scene(id: "agentchat-working-row", args: S.list, faults: "chat.reply=hang",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Check the fleet runners") }]) },
                  expect: "Working", hold: 1.0),
            Scene(id: "agentchat-tool-running", args: S.list, env: slow,
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Audit the runner labels") }]) },
                  expect: "lib.rs", timeout: 25, hold: 1.0),
            Scene(id: "agentchat-tool-output-loading", args: S.list, env: slow, reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.send(app, "Audit the runner labels") },
                         { C.pause(1.5); return nil }, { S.tapLabel(app, "lib.rs") }])
            }, expect: "Loading output", hold: 0.8),
            Scene(id: "agentchat-turn-stopped", args: S.list, env: slow, reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.send(app, "Audit the runner labels") }, { C.pause(2.0); return nil },
                         { C.tap(app.buttons["Stop"].firstMatch, "Stop") }])
            }, expect: "Stopped", hold: 0.8),
            Scene(id: "agentchat-turn-failed-card", args: S.list, faults: "chat.reply=fail-rate-limit",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Check the fleet runners") }]) },
                  expect: "Agent stopped", hold: 0.8),
            Scene(id: "agentchat-retrying-capacity", args: S.list, faults: "chat.reply=retry-busy",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Check the fleet runners") }]) },
                  expect: "Waiting for capacity", hold: 0.8),
            Scene(id: "agentchat-retrying-unavailable", args: S.list, faults: "chat.reply=retry-down",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Check the fleet runners") }]) },
                  expect: "Model API unavailable", hold: 0.8),
            Scene(id: "agentchat-prompt-not-sent", args: S.list, faults: "chat.send=unreachable",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Check the fleet runners") }]) },
                  expect: "Not sent", hold: 0.8),
            Scene(id: "agentchat-start-refusals", args: S.list, faults: "chat.history=none,chat.send=start-refused",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Check the fleet runners") }]) },
                  expect: "Not sent", hold: 0.8),
            Scene(id: "agentchat-start-waiting", args: S.list, faults: "chat.history=none,chat.send=start-waiting",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Check the fleet runners") }]) },
                  expect: "Waiting for", hold: 0.8),
            Scene(id: "agentchat-queue-paused", args: S.list, faults: "chat.reply=fail-pause", reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.send(app, "Check the fleet runners") }, { C.pause(1.0); return nil },
                         { app.typeText("Then restart the idle ones"); C.pause(0.4); return nil },
                         { C.tap(app.buttons.matching(NSPredicate(format: "label == 'Send' OR label == 'Queue'")).firstMatch, "Send (queue)") }])
            }, expect: "Paused after an error", timeout: 25, hold: 0.8),
        ])
    }

    // MARK: - Agent chat: tool cards, compaction, asks, find, slash commands

    @MainActor
    func test_6_chatCards() {
        run([
            Scene(id: "agentchat-tool-output-failed", args: S.list, faults: "chat.scene=output-cut",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.tapLabel(app, "cargo test -p") }]) },
                  expect: "Couldn't load the full output", hold: 0.6),
            Scene(id: "agentchat-tool-no-output", args: S.list, faults: "chat.scene=no-output",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.tapLabel(app, "reconnect-marker") }]) },
                  expect: "(no output)", hold: 0.6),
            Scene(id: "agentchat-tool-failed", args: S.list, faults: "chat.scene=tool-failed",
                  reach: { S.openWorkspace($0) }, expect: "Couldn't read", hold: 0.6),
            Scene(id: "agentchat-compaction-running", args: S.list, faults: "chat.reply=compact",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Keep going with the audit") }]) },
                  expect: "Compacting", hold: 0.8),
            Scene(id: "agentchat-compaction-failed", args: S.list, faults: "chat.reply=compact-fail",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "Keep going with the audit") }]) },
                  expect: "Compaction failed", timeout: 25, hold: 0.8),
            Scene(id: "agentchat-permission-sending", args: S.list + ["-cmuxMobile.dev.slowApproval", "YES"], reach: { app in
                C.steps([{ S.openWorkspace(app, "ws-ghostty", settle: 3) },
                         { C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Allow'")).firstMatch, "Allow") }])
            }, expect: "Sending", hold: 0.5),
            Scene(id: "agentchat-whoelse-none", args: S.list, faults: "chat.scene=whoelse-none",
                  reach: { S.openWorkspace($0) }, expectID: "agentChat.whoElse", hold: 0.6),
            Scene(id: "agentchat-find-no-results", args: S.list, reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Find in Chat") },
                         { C.tap(C.any(app, "agentChat.find.field"), "find field") }, { app.typeText("zzqx"); return nil }])
            }, expect: "No results", hold: 0.6),
            Scene(id: "agentchat-slash-unavailable", args: S.list, reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.send(app, "/continue nobody") }])
            }, expect: "No matching harness", hold: 0.6),
            // The Feed's answers render in pooled web views; a page that never says ready keeps the
            // host's plain-text fallback on screen.
            Scene(id: "markdown-web-fallback", args: ["-cmux-mobile-tab", "feed", "-devswitch.features.feed", "on"],
                  faults: "markdown.web=hang", reach: { _ in C.pause(4); return nil }, hold: 0.5),
        ])
    }

    // MARK: - Agent chat: subagents and /status

    @MainActor
    func test_7_subagentsStatus() {
        run([
            Scene(id: "agentchat-subagent-offline", args: S.list, faults: "chat.scene=subagents-running,chat.link=drop", reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Subagents") },
                         { C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Working' OR label CONTAINS[c] 'Running'")).firstMatch, "a running subagent") }])
            }, expect: "Mac offline", timeout: 30, hold: 0.6),
            Scene(id: "agentchat-subagent-states", args: S.list, faults: "chat.scene=subagents-ended",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Subagents") }]) },
                  expect: "Disconnected", hold: 0.6),
            Scene(id: "agentchat-subagents-empty", args: S.list, faults: "chat.history=none",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Subagents") }]) },
                  expect: "No subagents", hold: 0.6),
            Scene(id: "agentchat-subagent-not-found", args: S.list, faults: "chat.scene=subagents-ended,chat.reset=8", reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Subagents") },
                         { C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Failed'")).firstMatch, "a subagent") }])
            }, expect: "Subagent not found", timeout: 20, hold: 0.6),
            Scene(id: "agentchat-status-loading", args: S.list, faults: "chat.status=hang",
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "/status") }, { C.pause(1.0); return nil }]) },
                  hold: 0.8),
            Scene(id: "agentchat-status-failed", args: S.list,
                  reach: { app in C.steps([{ S.openWorkspace(app) }, { S.send(app, "/status") }]) },
                  expect: "Status is unavailable", hold: 0.6),
        ])
    }

    // MARK: - Agent chat: checkpoints

    @MainActor
    func test_8_checkpoints() {
        let open: @MainActor (XCUIApplication) -> String? = { app in C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Checkpoints") }]) }
        let restore: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ open(app) }, { C.pause(1.5); return nil },
                     { C.swipeLeft(app.cells.firstMatch, "a checkpoint row") }, { C.pause(0.6); return nil },
                     { C.tap(app.buttons["Restore"].firstMatch, "Restore") }, { C.pause(0.8); return nil },
                     { C.tap(app.buttons["Restore Files"].firstMatch, "Restore Files") }])
        }
        run([
            Scene(id: "agentchat-checkpoints-loading", args: S.list, faults: "chat.checkpoints=hang", reach: open, hold: 1.0),
            Scene(id: "agentchat-checkpoints-unavailable", args: S.list, faults: "chat.checkpoints=unavailable", reach: open,
                  expect: "Checkpoints unavailable"),
            Scene(id: "agentchat-checkpoints-failed", args: S.list, faults: "chat.checkpoints=fail", reach: open,
                  expect: "Couldn't load checkpoints"),
            Scene(id: "agentchat-checkpoints-empty", args: S.list, faults: "chat.checkpoints=empty", reach: open,
                  expect: "No checkpoints"),
            Scene(id: "agentchat-checkpoint-restoring", args: S.list, faults: "chat.restore=hang", reach: restore, hold: 0.8),
            Scene(id: "agentchat-checkpoint-restore-failed", args: S.list, faults: "chat.restore=refuse", reach: restore,
                  expect: "Couldn't restore the checkpoint", hold: 0.6),
        ])
    }

    // MARK: - Agent chat: Continue in…

    @MainActor
    func test_9_handoff() {
        let open: @MainActor (XCUIApplication) -> String? = { app in C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Continue in") }]) }
        let review: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ open(app) }, { C.pause(1.5); return nil },
                     { C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Codex'")).firstMatch, "the Codex target") }])
        }
        let start: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ review(app) }, { C.wait(C.any(app, "handoff.start"), "Start", timeout: 15) }, { C.pause(1.0); return nil },
                     { let toggle = app.switches.firstMatch
                       if toggle.exists, (toggle.value as? String) == "0" { toggle.tap() }
                       return nil },
                     { C.tap(C.any(app, "handoff.start"), "Start") }])
        }
        run([
            Scene(id: "agentchat-handoff-loading", args: S.list, faults: "chat.handoff=hang", reach: open, hold: 1.0),
            Scene(id: "agentchat-handoff-unavailable", args: S.list, faults: "chat.handoff=unavailable", reach: open,
                  expect: "Can't continue elsewhere"),
            Scene(id: "agentchat-handoff-failed", args: S.list, faults: "chat.handoff=fail", reach: open,
                  expect: "Couldn't load agents"),
            Scene(id: "agentchat-handoff-preparing", args: S.list, faults: "chat.prepare=hang", reach: review,
                  expect: "Preparing the summary", hold: 0.8),
            Scene(id: "agentchat-handoff-prepare-failed", args: S.list, faults: "chat.prepare=fail", reach: review,
                  expect: "Couldn't prepare the continuation"),
            Scene(id: "agentchat-handoff-starting", args: S.list, faults: "chat.handoff-start=hang", reach: start,
                  expect: "Starting", hold: 0.8),
            Scene(id: "agentchat-handoff-start-failed", args: S.list, faults: "chat.handoff-start=refuse", reach: start,
                  expect: "Couldn't start the handoff", hold: 0.6),
        ])
    }

    // MARK: - Agent chat: Session Info, its pages, Copy, Edit and Resend

    @MainActor
    func test_10_info() {
        let info: @MainActor (XCUIApplication) -> String? = { app in C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Session Info") }]) }
        run([
            Scene(id: "agentchat-edit-resend-sending", args: S.list, faults: "chat.history=seqs,fork.earlier=hang", reach: { app in
                C.steps([{ S.openWorkspace(app) },
                         { // An earlier turn's More (the top-most on screen; the last turn's would edit in place).
                           let more = app.buttons.matching(NSPredicate(format: "label == 'More'")).allElementsBoundByIndex
                               .filter { $0.isHittable }.min { $0.frame.minY < $1.frame.minY }
                           guard let more else { return "no earlier turn's More" }
                           return C.tap(more, "an earlier turn's More") }, { C.pause(1.0); return nil },
                         { C.tap(app.buttons["Edit and Resend"].firstMatch, "Edit and Resend") },
                         { C.wait(C.any(app, "chat.editEarlier.field"), "the edit sheet") },
                         { C.tap(C.any(app, "chat.editEarlier.send"), "Send") }])
            }, hold: 1.0),
            Scene(id: "agentchat-info-env-loading", args: S.list, faults: "chat.details=hang", reach: info, hold: 1.0),
            Scene(id: "agentchat-info-env-failed", args: S.list, reach: info, expect: "Session details are unavailable", hold: 0.6),
            Scene(id: "agentchat-info-permissions-loading", args: S.list, faults: "chat.permissions=hang",
                  reach: { app in C.steps([{ info(app) }, { C.scrollDown(app) }]) }, hold: 1.0),
            Scene(id: "agentchat-events-none", args: S.list,
                  reach: { app in C.steps([{ info(app) }, { C.scrollDown(app) }, { C.tap(C.any(app, "chat.info.inspector"), "Event Inspector") }]) },
                  expect: "No events for this chat"),
            Scene(id: "agentchat-events-empty", args: S.list, faults: "chat.journal=empty",
                  reach: { app in C.steps([{ info(app) }, { C.scrollDown(app) }, { C.tap(C.any(app, "chat.info.inspector"), "Event Inspector") }]) },
                  expect: "No events yet"),
            Scene(id: "agentchat-replay-loading", args: S.list, faults: "chat.replay=hang",
                  reach: { app in C.steps([{ info(app) }, { C.scrollDown(app) }, { C.tap(C.any(app, "chat.info.replay"), "Replay Conversation") }]) },
                  expect: "Loading this chat's history", hold: 0.8),
            Scene(id: "agentchat-replay-failed", args: S.list,
                  reach: { app in C.steps([{ info(app) }, { C.scrollDown(app) }, { C.tap(C.any(app, "chat.info.replay"), "Replay Conversation") }]) },
                  expect: "Couldn't load this chat's history"),
            Scene(id: "agentchat-replay-empty", args: S.list, faults: "chat.replay=empty",
                  reach: { app in C.steps([{ info(app) }, { C.scrollDown(app) }, { C.tap(C.any(app, "chat.info.replay"), "Replay Conversation") }]) },
                  expect: "Nothing to replay"),
            Scene(id: "agentchat-copy-working", args: S.list, faults: "chat.details=hang", reach: { app in
                C.steps([{ S.openWorkspace(app) }, { S.menu(app, "Copy") }, { C.pause(0.8); return nil },
                         { C.tap(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'chat.copy.'"))
                                   .element(boundBy: 1), "a Copy row") }])
            }, hold: 0.8),
        ])
    }
}
