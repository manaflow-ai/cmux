import XCTest

/// Every place a loading indicator shows in the app, held on screen for a recording, so the spinner
/// styles can be compared where they are used (I32).
///
/// Each place launches the DEBUG app on mock data, walks to the state with real taps, then prints
/// `SPINNER-MARK|BEGIN|<id>|<look>|<unix seconds>`, holds the state for its `hold`, and prints the
/// matching `END` line. A recording of the whole run (`simctl io recordVideo`) is cut at those
/// times; the simulator shares the host's clock. The test runner's `CMUX_SPINNER_STYLE` (set as
/// `TEST_RUNNER_CMUX_SPINNER_STYLE` on xcodebuild) is passed as `-devswitch.ui.spinner`, so one run
/// draws every spinner in one style; `auto` (or none) draws each role's own. `CMUX_SPINNER_ONLY`
/// (comma-separated ids) runs some places only, `CMUX_SPINNER_LOOKS` some looks (`light,dark`).
/// A place that cannot be reached prints `SPINNER-MISS|<id>|<look>|<why>` and is still held, so the
/// recording shows what the screen showed instead.
final class SpinnerPlacementsCaptureUITests: UIStateCaptureCase {
    struct Place {
        var id: String
        var args: [String] = []
        var env: [String: String] = [:]
        var signedIn = true
        /// Seconds to let a demo settle before the steps.
        var settle: Double = 2
        /// Seconds the state is held for the recording.
        var hold: Double = 4
        var reach: @MainActor (XCUIApplication) -> String? = { _ in nil }
    }

    private static let list = ["-cmux-mobile-tab", "workspaces"]
    private static let signedOut = ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_CLEAR_AUTH": "1", "CMUX_MOBILE_MOCK_AUTH_DELAY": "120"]
    private static let idleChat = ["-cmux-mobile-demo", "disclosure-chat"]
    /// The mock agent's tools, checkpoint restore and handoff start take 30 s (MockAgentSession).
    private static let agentWait = ["CMUX_MOBILE_MOCK_AGENT_WAIT_SECONDS": "30"]
    private static let runningChat = ["CMUX_MOBILE_LIST_SCREEN": "chat", "CMUX_MOBILE_LIST_COUNT": "4",
                                      "CMUX_MOBILE_LIST_SEND": "1", "CMUX_MOBILE_LIST_HOLD_TURN": "1",
                                      "CMUX_MOBILE_LIST_PASSES": "0"]
    /// Run only when `CMUX_SPINNER_ONLY` names them: on feat-cmux-next since 2026-12-04 the app's
    /// main thread stays busy (30 s) while the list rig types and sends its prompt into a running
    /// chat, with or without this branch, so a full run would stop there.
    private static let onlyWhenNamed: Set<String> = ["chat-first-token", "chat-jump-running"]

    @MainActor
    private static func openCmux(_ app: XCUIApplication) -> String? {
        tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row")
    }

    @MainActor
    private static func openGrid(_ app: XCUIApplication) -> String? {
        steps([{ openCmux(app) }, { pause(1.5); return tap(app.buttons["Tabs"].firstMatch, "Tabs button") }])
    }

    @MainActor
    private static func openTaskComposer(_ app: XCUIApplication) -> String? {
        steps([
            { tap(any(app, "workspaces.newTask"), "New Task button") },
            { any(app, "taskComposer.prompt").waitForExistence(timeout: 10) ? nil : "composer did not open" },
            { let next = app.buttons["Continue"].firstMatch
              if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
              return nil },
        ])
    }

    /// Taps until `shows` appears (a tap that lands while the screen still moves is lost): the
    /// short "sending" states last only 2 s, so the hold starts once the state is on screen.
    @MainActor
    private static func tapUntil(_ element: XCUIElement, _ what: String, shows: XCUIElement) -> String? {
        for _ in 0..<3 {
            if let miss = tap(element, what) { return miss }
            if shows.waitForExistence(timeout: 0.7) { return nil }
        }
        return "\(what) tapped 3 times, its sending state never showed"
    }

    @MainActor
    private static func chatSend(_ app: XCUIApplication, _ text: String) -> String? {
        steps([
            { wait(app.navigationBars.buttons["More"].firstMatch, "chat", timeout: 30) },
            { let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
              if bar.waitForExistence(timeout: 10) { _ = tap(bar, "composer bar") }
              return showKeyboard(app, field: app.textViews["chat.composer.field"], "chat composer") },
            { app.typeText(text); return nil },
            { tap(app.buttons["Send"].firstMatch, "Send") },
        ])
    }

    /// From the top of the list to the bottom of the screen, slowly, then held: a full pull.
    @MainActor
    private static func fullPull(_ app: XCUIApplication) -> String? {
        let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.33, dy: 0.25))
        let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.33, dy: 0.995))
        top.press(forDuration: 0.1, thenDragTo: bottom, withVelocity: .slow, thenHoldForDuration: 0.3)
        return nil
    }

    /// Flings a list to its end a few times (a paging footer comes into view).
    @MainActor
    private static func flingDown(_ app: XCUIApplication, times: Int) -> String? {
        for _ in 0..<times {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
                .press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)), withVelocity: .fast,
                       thenHoldForDuration: 0)
            pause(0.6)
        }
        return nil
    }

    @MainActor static var places: [Place] { [
        // MARK: The spinner lab (every style, every side; each role with its candidates)
        Place(id: "lab-roles", args: ["-cmux-mobile-spinner-lab", "roles"], settle: 1.5, hold: 4),
        Place(id: "lab-sizes", args: ["-cmux-mobile-spinner-lab", "sizes"], settle: 1.5, hold: 4),

        // MARK: Workspaces
        // WorkspacesList.swift:461, the first launch's skeleton rows (no Mac answered yet).
        Place(id: "workspaces-first-launch", args: ["-cmux-mobile-demo", "retry-first-launch"], settle: 3, hold: 3),
        // WorkspacesList.swift:1106 and the list's own placeholder rows (the first-load hand-off).
        Place(id: "workspaces-handoff", args: ["-cmux-mobile-demo", "retry-first-launch-handoff"], settle: 0.6, hold: 7),
        // WorkspacesList.swift:1754, a workspace row while its agent works (the row's status spinner).
        Place(id: "workspace-row-working", args: list, hold: 4),
        // AgentChatScreen.swift:670, New Workspace's agent chat starting ("Starting Claude…").
        Place(id: "agent-chat-starting", args: list + ["-cmux-mobile-mock-create-delay", "120"], hold: 4) { app in
            tap(any(app, "workspaces.new"), "New Workspace button")
        },
        // WorkspaceScreen.swift:206, a new tab on its way (the toast over the grid).
        Place(id: "new-tab-pending", args: list + ["-cmux-mobile-mock-create-delay", "120"], hold: 4) { app in
            steps([{ openGrid(app) }, { tap(app.buttons["New"].firstMatch, "New") },
                   { tap(label(app, contains: "New Terminal"), "New Terminal") }])
        },
        // TaskComposerScreen.swift:324, New Task's agent pill while the Mac's agents load.
        Place(id: "task-agents-loading", args: list + ["-cmux-mobile-fresh-task-setup", "-cmux-mobile-task-catalog", "slow"], hold: 4) { app in
            openTaskComposer(app)
        },
        // AgentChooser.swift:50, New Agent Chat With… while the Mac's agents load.
        Place(id: "agent-chooser-loading", args: list + ["-cmux-mobile-task-catalog", "slow"], hold: 4) { app in
            steps([{ openGrid(app) }, { tap(app.buttons["New"].firstMatch, "New") },
                   { tap(label(app, contains: "New Agent Chat With"), "New Agent Chat With…") }])
        },
        // AgentChatsGallery.swift:32 (the Chats list's first page on its way, AgentChatsScreen.swift:447's state).
        Place(id: "chats-first-page", args: ["-cmux-mobile-paged-lab", "agentchats:hold"], settle: 1, hold: 4),
        // PagedList.swift:494 in the Chats list: the next page that never comes.
        Place(id: "chats-paging-footer", args: ["-cmux-mobile-paged-lab", "agentchats:stall"], settle: 2, hold: 4) { app in
            flingDown(app, times: 3)
        },

        // MARK: Lists (PagedList, the shared list every list and chat uses)
        // PagedList.swift:146, a list's first page (6 s).
        Place(id: "list-first-page", args: ["-cmux-mobile-paged-lab", "down:slow", "-cmux-mobile-paged-lab-clean"], settle: 0.8, hold: 4),
        // PagedList.swift:146 as a chat (newest at the bottom).
        Place(id: "chat-list-first-page", args: ["-cmux-mobile-paged-lab", "up:slow", "-cmux-mobile-paged-lab-clean"], settle: 0.8, hold: 4),
        // PagedList.swift:494, a list's paging footer.
        Place(id: "list-paging-footer", args: ["-cmux-mobile-paged-lab", "down:stall", "-cmux-mobile-paged-lab-clean"], settle: 2, hold: 4) { app in
            flingDown(app, times: 3)
        },
        // ListPullToRefresh.swift, the pull's wheel while a refresh runs (the Workspaces list).
        Place(id: "pull-to-refresh", args: list, env: ["CMUX_MOBILE_LIST_REFRESH_SECONDS": "60"],
              settle: 3, hold: 4) { app in
            steps([{ wait(app.buttons["workspace.row.ws-cmux"], "workspace rows", timeout: 30) }, { fullPull(app) }])
        },

        // MARK: Terminal
        // TerminalConnectingView.swift (the skeleton of a terminal never opened here) before the Mac attaches.
        Place(id: "terminal-attaching", args: ["-cmux-mobile-demo", "retry-terminal"], settle: 3, hold: 3),
        // TerminalComposer.swift:39, the quiet line by the composer: the link dropped and is still
        // coming back after 10 s (the reattach demo holds it).
        Place(id: "terminal-attaching-line", args: ["-cmux-mobile-demo", "ws-terminal-reattach"], settle: 15, hold: 4),

        // MARK: Agent chat
        // ChatRowView.swift:180, a sent turn before its first token (the working row, held).
        Place(id: "chat-first-token", env: runningChat.merging(["CMUX_MOBILE_LIST_LEAVE_NEWEST": "0"]) { $1 }, settle: 6, hold: 4),
        // AgentChatScreen.swift:753, the jump button scrolled away from a running turn: its arrow alone, no
        // spinner badge (Aziz, 2026-12-04: "Jump to bottom buttons should never have these spinners").
        Place(id: "chat-jump-running", env: runningChat, settle: 7, hold: 4),
        // The same circle on the agent chat gallery's running transcript (`jump-running`): a long chat whose
        // last turn runs a command, read from two screens up. No list rig, so the base's send hang can't stop it.
        Place(id: "chat-jump-gallery", args: ["-cmux-mobile-agent-chat-gallery", "jump-running"], settle: 1, hold: 4) { app in
            steps([
                { wait(any(app, "chatGallery.ready.jump-running"), "gallery jump-running", timeout: 30) },
                { let list = app.collectionViews.firstMatch
                  guard list.waitForExistence(timeout: 5) else { return "no transcript" }
                  for _ in 0..<2 { list.swipeDown(velocity: .fast) }
                  return nil },
                { pause(1.2); return wait(app.buttons["Jump to bottom"].firstMatch, "Jump to bottom", timeout: 5) },
            ])
        },
        // ToolViews.swift:100 and :345, a turn running its tools (the mock agent's own turn).
        Place(id: "chat-tool-running", args: idleChat, env: agentWait, settle: 6, hold: 5) { app in
            steps([{ chatSend(app, "Summarize the transport layer") }, { pause(1.5); return nil }])
        },
        // AgentChatScreen.swift:670, an existing chat's history on its way (4 s).
        Place(id: "chat-history-loading", args: ["-cmux-mobile-demo", "slow-history-chat"], settle: 0.8, hold: 3),
        // CardViews.swift:122, Allow pressed on a permission card (2 s with the slow approval).
        Place(id: "chat-permission-approving", args: list + ["-cmuxMobile.dev.slowApproval", "YES"], hold: 1.5) { app in
            steps([
                { tap(app.buttons["workspace.row.ws-ghostty"], "ws-ghostty row") },
                { pause(1.5); return tap(app.buttons["Tabs"].firstMatch, "Tabs") },
                // The card's label is the tab's title ("Resolve merge conflicts, tab"; TabOverview.swift).
                { tap(app.buttons.matching(NSPredicate(format: "(label CONTAINS[c] 'codex' OR label CONTAINS[c] 'merge conflicts') AND label ENDSWITH ', tab'")).firstMatch,
                      "Codex card", timeout: 25) },
                { pause(2); return tapUntil(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Allow'")).firstMatch, "Allow",
                                            shows: label(app, contains: "Sending")) },
            ])
        },
        // ParityViews.swift:505 (a checkpoint restoring), :93 (a subagent running) and :765 (handoff starting):
        // the parity demo's own clock.
        Place(id: "parity-checkpoints", args: ["-CmuxMobileDemo", "acp-parity", "-CmuxMobileDemoPhases", "checkpoints"], env: agentWait,
              settle: 9, hold: 4),
        // The demo closes the handoff sheet 3 s after Start, whatever the answer: hold inside those 3 s.
        Place(id: "parity-handoff", args: ["-CmuxMobileDemo", "acp-parity", "-CmuxMobileDemoPhases", "handoff"], env: agentWait,
              settle: 8.6, hold: 2.5),
        // Subagents.swift / ParityViews.swift:93 in the subagents list: the running ones.
        Place(id: "parity-subagents", env: ["CMUX_MOBILE_LIST_SCREEN": "subagents", "CMUX_MOBILE_LIST_COUNT": "12",
                                            "CMUX_MOBILE_LIST_PASSES": "0", "CMUX_MOBILE_LIST_SETTLE": "0"], settle: 2, hold: 4),

        // MARK: Chief
        // ChiefHome.swift / ConversationViewController.swift:121, a Chief's history on its way (5 s); first, before
        // any other place keeps the mock Chief's transcript (a kept one shows at once).
        Place(id: "chief-history-loading", args: ["-cmux-mobile-demo", "chief-open", "-cmux-mobile-chief-slow-history"], settle: 1, hold: 3),
        // The Chief at work: a live run shows as the conversation's typing bubble.
        Place(id: "chief-working", args: ["-cmux-mobile-demo", "chief-open", "-cmux-mobile-chief-live"], settle: 5, hold: 4),
        // Chief chat sending: a message sent, the Chief's reply on its way (the conversation's typing bubble).
        Place(id: "chief-sending", args: ["-cmux-mobile-demo", "chief-open"], env: ["CMUX_MOBILE_CHIEF_TYPING_SECONDS": "30"],
              settle: 5, hold: 4) { app in
            steps([
                { showKeyboard(app, field: app.textViews["conversation.composer.text"], "Chief composer") },
                { app.typeText("Status?"); return nil },
                { tap(app.buttons["conversation.composer.send"], "send") },
            ])
        },
        // The main Chief at work on the Chief tab's root (no conversation pushed): the same typing bubble.
        Place(id: "chief-root-working", args: ["-cmux-mobile-tab", "chief", "-cmux-mobile-chief-live"], settle: 5, hold: 4) { app in
            wait(app.textViews["conversation.composer.text"], "the Chief tab's composer", timeout: 30)
        },
        // CloudMachinesScreen.swift:137 and :192, machines starting and being made.
        Place(id: "cloud-machines-busy", args: ["-cmux-mobile-recovery-gallery", "cloudmachines"], settle: 2, hold: 4),
        // CloudChatsScreen.swift:171 (A) and RecoveryGalleryRoot.swift:131 (C): a Cloud chat connecting.
        Place(id: "cloud-chat-connecting", args: ["-cmux-mobile-recovery-gallery", "cloud"], settle: 2, hold: 4),

        // MARK: Connecting to the Mac
        // ConnectionBanner.swift:142, the banner over Workspaces while the link comes back.
        Place(id: "banner-reconnecting", args: list + ["-cmux-mobile-banner-demo", "reconnecting"], hold: 3),
        Place(id: "banner-pairing", args: list + ["-cmux-mobile-banner-demo", "pairing"], hold: 3),
        // ConnectMac.swift:128/151, Connect a Mac waiting for the Mac's answer.
        Place(id: "connect-mac", args: ["-cmux-mobile-demo", "connect-mac"], settle: 2.5, hold: 3),
        // ConnectMac.swift:274, setup's pairing step waiting for a Mac to come online.
        Place(id: "setup-pair-waiting", args: ["-cmux-mobile-setup-pair"], env: ["CMUX_MOBILE_MOCK_AUTH": "1"], signedIn: false, settle: 2.4, hold: 3),
        // RecoveryGalleryRoot.swift:201/206 (the design gallery's reconnect alternatives; ListStatusRow.swift:37).
        Place(id: "reconnect-gallery", args: ["-cmux-mobile-recovery-gallery", "reconnect"], settle: 2, hold: 4),
        // FeedScreen.swift:247, the Feed waiting for the Mac's first answer.
        Place(id: "feed-connecting", args: ["-cmux-mobile-demo", "retry-feed-connecting"], settle: 3, hold: 3),
        // ScreenSharingPage.swift:139, Screen Sharing finding Macs.
        Place(id: "screen-sharing-finding", args: ["-cmux-mobile-settings-page", "screenSharing", "-cmux-mobile-screen-sharing-demo", "finding"],
              settle: 2, hold: 3),

        // Setup.swift:385, setup's team step (skeleton rows) while the teams load.
        Place(id: "setup-teams-loading", args: ["-cmux-mobile-no-restore", "-cmuxMobile.setupComplete", "NO"],
              env: ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_MOCK_TEAMS_DELAY": "120"], signedIn: false, settle: 3, hold: 3) { app in
            steps([{ tap(app.buttons["setup.intro.skip"], "intro Skip") }, { wait(any(app, "setup.teams.loading"), "teams loading") }])
        },
        // PairCodeScanner.swift:58, the pairing scanner asking for the camera.
        Place(id: "pair-scanner", args: ["-cmux-mobile-settings-page", "devices"], settle: 2, hold: 3) { app in
            steps([{ scrollDown(app, times: 1) }, { tap(any(app, "settings.scanMacCode"), "Scan QR row") }])
        },

        // MARK: Buttons
        // Buttons.swift:111 (PrimaryCapsule): email sign-in's Continue while the code is sent.
        Place(id: "button-email-continue", env: signedOut, signedIn: false, settle: 5, hold: 3) { app in
            steps([
                { tap(label(app, contains: "Continue with email"), "Continue with email") },
                { showKeyboard(app, field: app.textFields.firstMatch, "email field") },
                { app.typeText("someone@example.com"); return nil },
                { tap(app.buttons["Continue"].firstMatch, "Continue") },
            ])
        },
        // EmailSignIn.swift:149, the code being checked.
        Place(id: "email-code-verifying", args: ["-cmux-mobile-email", "someone@example.com", "-cmux-mobile-no-restore"],
              env: signedOut, signedIn: false, settle: 4, hold: 3) { app in
            steps([{ wait(app.textFields["Code"].firstMatch, "code field") }, { app.textFields["Code"].firstMatch.tap(); app.typeText("424242"); return nil }])
        },
        // FeedRowCell.swift:129, a Feed permission row's Allow on its way (2 s with the slow approval). The parity
        // demo's scripted swipe allows it (the row's own Allow button takes no synthesized tap on mock data).
        Place(id: "feed-permission-sending", args: ["-CmuxMobileDemo", "acp-parity", "-CmuxMobileDemoPhases", "swipe",
                                                    "-cmuxMobile.dev.slowApproval", "YES"], settle: 1, hold: 1.2) { app in
            wait(any(app, "feed.permission.pending"), "the row's Sending…", timeout: 15)
        },
    ] }

    @MainActor
    func testSpinnerPlacements() {
        let env = ProcessInfo.processInfo.environment
        let style = env["CMUX_SPINNER_STYLE"] ?? "auto"
        let only = env["CMUX_SPINNER_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        let looks = env["CMUX_SPINNER_LOOKS"].map { $0.split(separator: ",").compactMap { Look(rawValue: String($0)) } } ?? Look.allCases
        for place in Self.places where only?.contains(place.id) ?? !Self.onlyWhenNamed.contains(place.id) {
            for look in looks {
                XCUIDevice.shared.appearance = look.device
                XCUIDevice.shared.orientation = .portrait
                let app = XCUIApplication()
                if place.signedIn {
                    app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
                    if !place.args.contains("-cmux-mobile-setup-pair") && !place.args.contains("-cmuxMobile.setupComplete") {
                        app.launchArguments += ["-cmuxMobile.setupComplete", "YES"]
                    }
                }
                if !place.args.contains("-cmux-mobile-demo") && !place.args.contains("-cmux-mobile-tab")
                    && !place.args.contains("-cmux-mobile-no-restore") {
                    app.launchArguments += ["-cmux-mobile-no-restore"]
                }
                app.launchArguments += ["-cmuxMobile.settings.appearance", look.rawValue,
                                        "-cmux-mobile-gallery-appearance", look.rawValue, "-devswitch.ui.spinner", style]
                app.launchArguments += place.args
                for (key, value) in place.env { app.launchEnvironment[key] = value }
                app.launch()
                _ = app.wait(for: .runningForeground, timeout: 20)
                Self.pause(place.settle)
                if place.signedIn { pickTeamIfAsked(app) }
                if let miss = place.reach(app) { print("SPINNER-MISS|\(place.id)|\(look.rawValue)|\(miss)") }
                Self.pause(0.4)
                print("SPINNER-MARK|BEGIN|\(place.id)|\(look.rawValue)|\(Date().timeIntervalSince1970)")
                Self.pause(place.hold)
                print("SPINNER-MARK|END|\(place.id)|\(look.rawValue)|\(Date().timeIntervalSince1970)")
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = "spinner~~\(place.id)~~\(look.rawValue)~~\(style)"
                shot.lifetime = .keepAlways
                add(shot)
                app.terminate()
            }
        }
    }
}
