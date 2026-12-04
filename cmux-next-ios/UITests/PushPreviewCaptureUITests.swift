import XCTest

/// Every kind of cmux push as a person sees it outside the app (I63, push previews): the
/// collapsed notification in Notification Center, a stack of one thread, the banner over the
/// app, the lock screen as they arrive on it and each one's long look (the content extension),
/// in the appearance the test names. The pushes are the decrypted form the service extension opens from a sealed
/// push (the v2 `cmuxMobile` payload the Mac's host seals, `context` included), posted by the
/// DEBUG simulator stand-in (`SimulatedServiceExtension`), which runs the extension's own chain
/// and writes the banner with `PushBanner`, so the text is what a phone shows. Each fixture
/// matches what the host makes of that agent's documented hook or notify JSON
/// (`notify_terminal.rs`, `notify.rs`); nothing is sent anywhere.
///
/// Attachments: `push~~<group>~~<id>~~<look>`; the report pairs them across commits.
final class PushPreviewCaptureUITests: XCTestCase {
    static let mac = "0f1e2d3c4b5a69788796a5b4c3d2e1f0"

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testPushPreviewsLight() { capture(.light) }

    @MainActor func testPushPreviewsDark() { capture(.dark) }

    /// One push: its payload, category and the word its notification is found by (its workspace).
    struct Push {
        var id: String
        var find: String
        var category: String
        var payload: [String: Any]
    }

    static func push(_ id: String, kind: String, agent: String, workspace: String, tab: String? = nil, session: String? = nil,
                     category: String? = nil, extra: [String: Any] = [:], context: [String: Any]? = nil) -> Push {
        var p: [String: Any] = ["v": 2, "mac": mac, "macName": "Mac mini", "kind": kind, "eventId": "capture-\(id)",
                                "agent": agent, "place": workspace, "workspace": workspace, "workspaceId": "ws-\(id)",
                                "postedAt": Int(Date().timeIntervalSince1970)]
        if let tab { p["tabId"] = tab; p["notificationId"] = "n\(id)" }
        if let session { p["sessionId"] = session }
        if let context { p["context"] = context }
        for (k, v) in extra { p[k] = v }
        let category = category ?? "CMUX_MOBILE_\(kind.uppercased())"
        return Push(id: id, find: workspace, category: category, payload: p)
    }

    /// The APNs body the stand-in posts: no alert (the phone writes it), the kind's category and thread.
    static func body(_ push: Push) -> [String: Any] {
        let p = push.payload
        let thread = [p["sessionId"], p["tabId"]].compactMap { $0 as? String }.first.map { "\(mac):\($0)" } ?? mac
        return ["aps": ["category": push.category, "mutable-content": 1, "thread-id": thread], "cmuxMobile": p]
    }

    // MARK: Fixtures (what the host makes of each agent's hook JSON)

    /// Asks: approvals and a question.
    static var asks: [Push] { [
        // Claude Code PermissionRequest {"tool_name":"Bash","tool_input":{"command":…,"description":…}} in a terminal tab.
        push("cc-bash", kind: "permission", agent: "Claude Code", workspace: "api-server", tab: "s7", category: "CMUX_MOBILE_TERMINAL",
             extra: ["title": "Bash", "state": "waiting", "replyable": false],
             context: ["action": "command", "tool": "Bash", "detail": "npm run migrate -- --env staging",
                       "reason": "Apply the pending schema migration to staging", "folder": "api-server", "branch": "feat/billing"]),
        // Codex PermissionRequest: the command as its argv (["git","push",…]) joined.
        push("codex-push", kind: "permission", agent: "Codex", workspace: "cmux-next", tab: "s9", category: "CMUX_MOBILE_TERMINAL",
             extra: ["title": "Bash", "state": "waiting", "replyable": false],
             context: ["action": "command", "tool": "Bash", "detail": "git push --force-with-lease origin ios-next/push-previews",
                       "folder": "cmux-next", "branch": "ios-next/push-previews"]),
        // An agent chat's (acpmux) permission: the tool's title, its options.
        push("chat-edit", kind: "permission", agent: "Claude", workspace: "ios-app", session: "chat-edit",
             extra: ["permissionId": "perm-edit", "title": "Edit SealedPush.swift", "state": "waiting",
                     "options": [["id": "allow-once", "label": "Allow once", "kind": "allow_once"],
                                 ["id": "allow-always", "label": "Always allow", "kind": "allow_always"],
                                 ["id": "deny", "label": "Deny", "kind": "reject_once"]]],
             context: ["action": "edit", "tool": "Edit", "detail": "CmuxMobileKit/Sources/CmuxMobileNotifications/SealedPush.swift",
                       "folder": "cmux-next-ios", "branch": "main"]),
        // Claude Code AskUserQuestion in a terminal tab, its options read.
        push("cc-question", kind: "question", agent: "Claude Code", workspace: "docs-site", tab: "s11", category: "CMUX_MOBILE_QUESTION",
             extra: ["title": "Which docs version should the redirect point to?", "state": "waiting",
                     "questions": [["question": "Which docs version should the redirect point to?", "header": "Version",
                                    "multiSelect": false, "allowsOther": true,
                                    "options": [["label": "v2 (current)"], ["label": "v1 (legacy)"]]]]],
             context: ["action": "question", "folder": "docs-site", "branch": "main"]),
    ] }

    /// Finished turns and errors.
    static var done: [Push] { [
        // Claude Code Stop {"last_assistant_message": …}.
        push("cc-done", kind: "completed", agent: "Claude Code", workspace: "payments", tab: "s12", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false],
             context: ["action": "finished", "detail": "Fixed the 2 failing auth tests and pushed the branch. The diff is ready for review.",
                       "folder": "payments", "branch": "fix/auth-tests"]),
        // Codex Stop with a multi-line last message.
        push("codex-done", kind: "completed", agent: "Codex", workspace: "infra", tab: "s13", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false],
             context: ["action": "finished", "detail": "Terraform plan is clean.\n3 to add, 0 to change, 0 to destroy.\nApply when you're ready.",
                       "folder": "infra", "branch": "main"]),
        // Codex PostToolUseFailure / StopFailure {"error": …}: the terminal's error notification.
        push("codex-error", kind: "terminal", agent: "Codex", workspace: "web-app", tab: "s14",
             extra: ["title": "Codex reported an error", "state": "failed", "replyable": false],
             context: ["action": "error", "detail": "error[E0425]: cannot find value `sealer` in this scope",
                       "folder": "web-app", "branch": "main"]),
        // An agent chat's failed turn (`lastTurn.errorText`).
        push("chat-failed", kind: "failed", agent: "Codex", workspace: "release", session: "chat-failed",
             extra: ["state": "failed", "body": "Turn failed: the model's context window is full"],
             context: ["action": "error", "detail": "Turn failed: the model's context window is full", "folder": "release"]),
    ] }

    /// Other terminal agents: what each one's hook gives.
    static var others: [Push] { [
        push("gemini-done", kind: "completed", agent: "Gemini CLI", workspace: "ml-eval", tab: "s15", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false],
             context: ["action": "finished", "detail": "Eval finished: accuracy 91.4% (+2.1). Report saved to eval/report.md.",
                       "folder": "ml-eval"]),
        push("cursor-done", kind: "completed", agent: "Cursor", workspace: "landing", tab: "s16", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false],
             context: ["action": "finished", "detail": "Updated the hero copy and swapped the pricing table to the new tiers.",
                       "folder": "landing", "branch": "copy/hero"]),
        // OpenCode session.idle carries no message: the banner says only that it finished.
        push("opencode-done", kind: "completed", agent: "OpenCode", workspace: "cli-tools", tab: "s17", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false], context: ["action": "finished", "folder": "cli-tools"]),
        // GitHub Copilot CLI's Notification (its turn end) carries no message either.
        push("copilot-done", kind: "completed", agent: "GitHub Copilot", workspace: "backend", tab: "s18", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false], context: ["action": "finished", "folder": "backend", "branch": "main"]),
    ] }

    /// A program's own alert, an agent cmux doesn't know, Chief, and a long command.
    static var generic: [Push] { [
        // OSC 9 / `cmux notify` from a program.
        push("osc", kind: "terminal", agent: "Terminal", workspace: "monorepo", tab: "s19",
             extra: ["title": "Build done", "body": "All 12 targets passed in 4m 12s", "state": "notified", "replyable": false]),
        // A hook from an agent the host has no name for.
        push("unknown", kind: "completed", agent: "Your agent", workspace: "scratch", tab: "s20", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false], context: ["action": "finished", "folder": "scratch"]),
        push("chief", kind: "chief", agent: "Chief", workspace: "Home", category: "CMUX_MOBILE_CHIEF",
             extra: ["conversationId": "home", "title": "Chief", "body": "The nightly is green again. Two PRs are ready for you to try."]),
        push("long-command", kind: "permission", agent: "Claude Code", workspace: "data-pipeline", tab: "s21", category: "CMUX_MOBILE_TERMINAL",
             extra: ["title": "Bash", "state": "waiting", "replyable": false],
             context: ["action": "command", "tool": "Bash",
                       "detail": "docker compose -f deploy/docker-compose.prod.yml run --rm migrate bundle exec rake db:migrate:with_data VERSION=20261204101500 && docker compose -f deploy/docker-compose.prod.yml restart worker scheduler",
                       "reason": "Run the backfill migration, then restart the workers so they pick up the new schema",
                       "folder": "data-pipeline", "branch": "backfill/2026-12"]),
    ] }

    /// Edge cases and one thread's stack (three events of one tab).
    static var edges: [Push] { [
        push("stack-1", kind: "completed", agent: "Claude Code", workspace: "grouped", tab: "s30", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false], context: ["action": "finished", "detail": "Step 1 of 3 done: schema drafted.", "folder": "grouped"]),
        push("stack-2", kind: "completed", agent: "Claude Code", workspace: "grouped", tab: "s30", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false], context: ["action": "finished", "detail": "Step 2 of 3 done: handlers written.", "folder": "grouped"]),
        push("stack-3", kind: "permission", agent: "Claude Code", workspace: "grouped", tab: "s30", category: "CMUX_MOBILE_TERMINAL",
             extra: ["title": "Bash", "state": "waiting", "replyable": false],
             context: ["action": "command", "tool": "Bash", "detail": "pnpm test --filter api", "folder": "grouped"]),
        push("long-path", kind: "permission", agent: "Claude Code", workspace: "design-system", tab: "s22", category: "CMUX_MOBILE_TERMINAL",
             extra: ["title": "Edit", "state": "waiting", "replyable": false],
             context: ["action": "edit", "tool": "Edit",
                       "detail": "packages/ui/src/components/navigation/sidebar/SidebarSectionHeader.accessibility.test.tsx",
                       "folder": "design-system", "branch": "a11y/sidebar"]),
        push("emoji", kind: "completed", agent: "Claude Code", workspace: "phone-app 📱", tab: "s23", category: "CMUX_MOBILE_TERMINAL",
             extra: ["state": "finished", "replyable": false],
             context: ["action": "finished", "detail": "✅ Shipped the onboarding fix 🎉\nAll 48 tests pass.\nNext: look over the screenshots.",
                       "folder": "phone-app", "branch": "fix/onboarding"]),
    ] }

    /// Each batch, and the pushes whose long look is captured (one thread's newest stands for its stack).
    static var batches: [(String, [Push], [Push])] { [
        ("asks", asks, asks),
        ("done", done, done),
        ("others", others, others),
        // Chief's reply shows no banner over the app's Home, where its chat is: no long look from a banner.
        ("generic", generic, generic.filter { $0.id != "chief" }),
        ("edges", edges, Array(edges.dropFirst(2))),
    ] }

    static func json(_ pushes: [Push]) -> String {
        let data = try? JSONSerialization.data(withJSONObject: pushes.map(body), options: [.sortedKeys])
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    // MARK: Capture

    /// Seconds out the lock screen's pushes are scheduled: long enough to lock the phone first.
    static let lockDelay: UInt32 = 10

    @MainActor
    private func capture(_ appearance: XCUIDevice.Appearance) {
        let look = appearance == .dark ? "dark" : "light"
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = appearance
        sleep(2)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let app = XCUIApplication()
        guard primeNotifications(app, springboard, look: look) else { return }
        for (group, pushes, looks) in Self.batches {
            // The banner of the newest, over the app (it presents banners for a chat that is not open).
            launch(app, pushes: pushes)
            let banner = springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").firstMatch
            if banner.waitForExistence(timeout: 10) {
                // The batch lands half a second apart: the newest on top.
                sleep(UInt32(pushes.count / 2 + 1))
                attach("push~~\(group)~~banner~~\(look)")
            } else {
                attach("push~~\(group)~~banner~~\(look)~~missing")
                XCTFail("no banner over the app for the \(group) batch (\(look))")
            }
            sleep(2)
            XCUIDevice.shared.press(.home)
            sleep(1)
            app.terminate()
            sleep(1)
            // The lock screen: the batch arrives while the phone is locked.
            launch(app, pushes: pushes, delay: Self.lockDelay)
            sleep(2)
            XCUIDevice.shared.press(.home)
            sleep(1)
            lockScreen("push~~\(group)~~lock~~\(look)", wait: Self.lockDelay + UInt32(pushes.count) + 3)
            app.terminate()
            sleep(1)
            // Notification Center: the same batch as a list.
            openCenter(springboard)
            attach("push~~\(group)~~center~~\(look)")
            note(springboard, "\(group)-center-\(look)")
            XCUIDevice.shared.press(.home)
            sleep(1)
            // Each one's long look (the content extension): the app in front posts it alone and its
            // banner is pulled down, the way a person opens it.
            for push in looks {
                longLook(app, springboard, push: push, name: "push~~\(group)~~\(Self.slug(push.find))~~\(look)")
            }
        }
    }

    static func slug(_ text: String) -> String {
        String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" }.map(Character.init))
    }

    @MainActor
    private func launch(_ app: XCUIApplication, pushes: [Push], delay: UInt32? = nil) {
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEV_PUSH_ACCOUNT"] = "capture-user"
        app.launchEnvironment["CMUX_MOBILE_DEV_PUSH_CLEAR"] = "1"
        app.launchEnvironment["CMUX_MOBILE_DEV_SERVICE_PUSH"] = Self.json(pushes)
        app.launchEnvironment["CMUX_MOBILE_DEV_PUSH_DELAY"] = delay.map(String.init) ?? ""
        app.launchArguments = ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore"]
        app.launch()
    }

    /// Notifications allowed and reaching the screen before anything is captured: the first
    /// launch on a new simulator asks (Allow is tapped whenever it shows), and a probe push's
    /// banner must show over the app. A run where it never does fails here, with its frames,
    /// instead of passing with empty captures (the dark run at 8f2e2bf7 delivered nothing).
    @MainActor
    private func primeNotifications(_ app: XCUIApplication, _ springboard: XCUIApplication, look: String) -> Bool {
        let probe = Self.push("probe", kind: "completed", agent: "Claude Code", workspace: "probe-run", tab: "s99",
                              category: "CMUX_MOBILE_TERMINAL", extra: ["state": "finished", "replyable": false],
                              context: ["action": "finished", "folder": "probe-run"])
        let allow = springboard.alerts.buttons["Allow"].firstMatch
        let banner = springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView")
            .matching(NSPredicate(format: "label CONTAINS[c] %@", "probe-run")).firstMatch
        for attempt in 1...3 {
            launch(app, pushes: [probe])
            let deadline = Date().addingTimeInterval(45)
            var shown = false
            while Date() < deadline, !shown {
                if allow.exists { allow.tap(); sleep(1) }
                shown = banner.exists
                if !shown { usleep(500_000) }
            }
            if !shown {
                attach("push~~prime~~attempt\(attempt)~~\(look)")
                note(springboard, "prime-\(attempt)-\(look)")
            }
            XCUIDevice.shared.press(.home)
            sleep(1)
            app.terminate()
            sleep(2)
            if shown { return true }
        }
        XCTFail("no cmux notification reached the screen in 3 launches (\(look)): frames push~~prime~~attempt*")
        return false
    }

    /// The lock screen as the batch arrives on it: locked, the pushes land, then woken (not unlocked);
    /// then unlocked to the home screen.
    @MainActor
    private func lockScreen(_ name: String, wait: UInt32) {
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(wait)
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(3)
        attach(name)
        XCUIDevice.shared.press(.home)
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(1)
    }

    /// Notification Center from the top edge, its stack opened into a list.
    @MainActor
    private func openCenter(_ springboard: XCUIApplication) {
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.005))
            .press(forDuration: 0.1, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.6)))
        sleep(2)
        let platter = springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").firstMatch
        if platter.waitForExistence(timeout: 6) {
            platter.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: platter.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: -3.5)))
            sleep(2)
        }
    }

    /// The long look of `push`: the app in front posts it alone, and its banner is pulled down
    /// (ApprovalNotificationCaptureUITests opens the approval card the same way).
    @MainActor
    private func longLook(_ app: XCUIApplication, _ springboard: XCUIApplication, push: Push, name: String) {
        launch(app, pushes: [push])
        let match = NSPredicate(format: "label CONTAINS[c] %@", push.find)
        let banner = springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").matching(match).firstMatch
        if banner.waitForExistence(timeout: 12) {
            let from = banner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let to = banner.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 6.0))
            from.press(forDuration: 0.2, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.5)
            sleep(3)
            attach(name)
        } else {
            attach(name + "~~missing")
            note(springboard, name + "-missing")
            XCTFail("no banner for \(push.id) over the app: \(name)~~missing")
        }
        XCUIDevice.shared.press(.home)
        sleep(1)
        app.terminate()
        sleep(1)
    }

    @MainActor
    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func note(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(string: app.debugDescription)
        attachment.name = "tree-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
