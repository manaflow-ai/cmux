import XCTest

/// In-action states report, lane `workspaces`: the Workspaces list, its shell toasts and banners,
/// a workspace's page, the team sidebar and the live connection layer's copy, each on the real
/// screen with the failure happening underneath (see `InActionStateCapture.swift`).
///
/// Connection states run the mock account on the real live coordinator (`live=on|fresh`, `MockLive`
/// in CmuxMobileShell): the cmux service and the Mac are in-process fakes, and `CMUX_MOBILE_FAULTS`
/// makes them hang, fail or drop, so the real coordinator publishes the real banners and page states.
/// The other states run plain mock mode with a fault in the mock layer (`MockFaults` in each module).
final class InActionWorkspacesCaptureUITests: InActionCaptureCase {
    static let list = ["-cmux-mobile-tab", "workspaces"]

    /// Iteration only: the scenes still to verify (nil: every scene, the final run).
    static let focus: Set<String>? = ["workspace-tab-still-opening"]

    @MainActor
    func lane(_ scenes: [Scene]) {
        run(scenes.filter { Self.focus?.contains($0.id) ?? true })
    }

    // MARK: Reach helpers

    @MainActor
    static func openCmux(_ app: XCUIApplication) -> String? {
        C.steps([{ C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row", timeout: 30) }, { C.pause(1.5); return nil }])
    }

    @MainActor
    static func pageMenu(_ app: XCUIApplication) -> String? {
        // The paged strip (horizontal tabs on): the active chip carries the tab's menu.
        let chips = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'"))
        if chips.firstMatch.waitForExistence(timeout: 2) {
            let mid = app.frame.midX
            var best: XCUIElement?
            var bestDistance = CGFloat.infinity
            for i in 0..<min(chips.count, 12) {
                let chip = chips.element(boundBy: i)
                guard C.onScreen(chip) else { continue }
                let d = abs(chip.frame.midX - mid)
                if d < bestDistance { bestDistance = d; best = chip }
            }
            if let best {
                best.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                C.pause(1)
                return nil
            }
        }
        // A terminal page: its title (`zsh, ~/…`) opens the page menu; a collapsed bar expands first.
        let show = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Show toolbar'")).firstMatch
        if show.exists, C.onScreen(show) { show.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); C.pause(0.8) }
        let title = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'zsh'")).firstMatch
        if title.exists, C.onScreen(title), title.frame.minY < 200 {
            title.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            C.pause(1)
            return nil
        }
        // Any other page: the toolbar's Page Menu glyph.
        let glyph = app.buttons["Page Menu"].firstMatch
        guard glyph.waitForExistence(timeout: 3) else { return "no Page Menu, tab chip or terminal title" }
        return C.tap(glyph, "Page Menu")
    }

    /// A menu row by its title: the first matching button inside the window (a menu keeps
    /// hidden copies of some rows, such as key commands, off screen).
    @MainActor
    static func menuItem(_ app: XCUIApplication, _ text: String) -> String? {
        let rows = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", text))
        let deadline = Date().addingTimeInterval(8)
        repeat {
            for i in 0..<min(rows.count, 8) {
                let row = rows.element(boundBy: i)
                guard row.exists, C.onScreen(row), app.frame.contains(CGPoint(x: row.frame.midX, y: row.frame.midY)) else { continue }
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                return nil
            }
            C.pause(0.5)
        } while Date() < deadline
        return C.tap(C.label(app, contains: text), text)
    }

    /// The workspace's zsh terminal tab (`ws-cmux` opens on its agent chat), from the Tabs overview.
    @MainActor
    static func openZsh(_ app: XCUIApplication) -> String? {
        C.steps([{ openCmux(app) }, { C.tap(app.buttons["Tabs"].firstMatch, "Tabs") },
                 { C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'zsh'")).firstMatch, "zsh card") },
                 { C.pause(1.5); return nil }])
    }

    /// Runs a page-menu row through the Command Palette (which lists every row of the page's
    /// menus, searchable): the palette's search for `query`, then the row titled `row`.
    @MainActor
    static func palette(_ app: XCUIApplication, _ query: String, row: String) -> String? {
        C.steps([
            { pageMenu(app) }, { menuItem(app, "Command Palette") }, { C.pause(1); return nil },
            { C.showKeyboard(app, field: app.searchFields.firstMatch, "palette search") }, { app.typeText(query); return nil },
            { C.pause(0.8); return nil }, { menuItem(app, row) }, { C.pause(1.2); return nil },
        ])
    }

    /// The Folder Access prompt's Allow (its button carries `folders.ask.allow` twice: the first one).
    @MainActor
    static func allowFolders(_ app: XCUIApplication, required: Bool) -> String? {
        let allow = app.buttons["folders.ask.allow"].firstMatch
        guard allow.waitForExistence(timeout: required ? 8 : 5) else { return required ? "no Allow" : nil }
        allow.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        return nil
    }

    /// Filters the list to one Mac (`workspaces.filter.<id>`).
    @MainActor
    static func filter(_ app: XCUIApplication, to macID: String, after: Double = 0) -> String? {
        let name = macID == "mbp" ? "MacBook Pro" : "Mac Studio"
        return C.steps([
            { C.pause(after); return nil },
            { C.tap(C.any(app, "workspaces.filter"), "Mac filter", timeout: 30) },
            { C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch, "filter \(name)") },
        ])
    }

    /// The Mac filter persists across launches: back to all Macs after a scoped scene.
    static let unfilter: @MainActor (XCUIApplication) -> Void = { app in
        _ = C.steps([{ C.tap(C.any(app, "workspaces.filter"), "Mac filter", timeout: 5) },
                     { C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'All Macs'")).firstMatch, "all Macs", timeout: 5) }])
    }

    /// A change on the mock Mac's side (`MockStripMac`, `mac.events=on`).
    static func macEvent(_ action: String) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             CFNotificationName("com.cmux.mock.strip.\(action)" as CFString), nil, nil, true)
    }

    // MARK: Shell banners on the live path

    @MainActor
    func testConnectionBanners() {
        lane([
            Scene(id: "banner-connecting", args: Self.list, faults: "live=on,link=hang", expect: "Connecting", timeout: 25),
            Scene(id: "banner-reconnecting", args: Self.list, faults: "live=on,link=drop", expect: "Reconnecting", timeout: 40),
            Scene(id: "banner-offline-phone", args: Self.list, faults: "live=on,net=offline", expect: "Offline", timeout: 25),
            Scene(id: "banner-mac-offline", args: Self.list, faults: "live=on,link=fail,macs=offline", expect: "Offline", timeout: 30),
            // "Connected" shows for 1.5 s once the link is back after "Reconnecting…", shorter than an
            // accessibility query takes: screenshots are taken back to back while "Reconnecting" shows
            // and just after it goes (kept as `+t-N`, the last ones before the scene's own frame), and
            // the frame that shows the pill is the scene's (picked by eye; result.json names it).
            Scene(id: "banner-connected", args: Self.list, faults: "live=on,link=flap", reach: { [unowned self] app in
                C.steps([
                    { C.wait(C.label(app, contains: "Reconnecting"), "Reconnecting first", timeout: 30) },
                    {
                        let reconnecting = C.label(app, contains: "Reconnecting")
                        var ring: [XCUIScreenshot] = []
                        let deadline = Date().addingTimeInterval(45)
                        var gone = 0
                        var n = 0
                        while Date() < deadline, gone < 8 {
                            ring.append(XCUIScreen.main.screenshot())
                            if ring.count > 10 { ring.removeFirst() }
                            n += 1
                            if gone > 0 { gone += 1 } else if n % 3 == 0, !reconnecting.exists { gone = 1 }
                        }
                        for (i, shot) in ring.enumerated() {
                            let a = XCTAttachment(screenshot: shot)
                            a.lifetime = .keepAlways
                            a.name = "inaction~~banner-connected+t-\(i + 1)~~\(XCUIDevice.shared.appearance == .dark ? "dark" : "light")"
                            self.add(a)
                        }
                        return gone > 0 ? nil : "Reconnecting never went"
                    },
                ])
            }, hold: 0),
            Scene(id: "banner-pairing", args: Self.list, faults: "live=on,pair=pending", expect: "Approve this iPhone", timeout: 25),
            Scene(id: "banner-pairing-reset", args: Self.list, faults: "live=on,pair=reset", expect: "again on", timeout: 25),
            Scene(id: "banner-pairing-denied", args: Self.list, faults: "live=on,pair=denied", expect: "did not allow", timeout: 25),
            Scene(id: "banner-pairing-failed", args: Self.list, faults: "live=on,pair=timeout", expect: "Pairing failed", timeout: 25),
            Scene(id: "pairing-failures", args: Self.list, faults: "live=on,pair=rate_limited", expect: "Pairing failed", timeout: 25),
            Scene(id: "banner-signed-out", args: Self.list, faults: "live=on,link=unauthorized", expect: "signed out", timeout: 30),
            Scene(id: "link-status-line", args: Self.list, faults: "live=on,link=fail",
                  reach: { app in C.steps([{ C.pause(14); return nil }, { C.tap(C.any(app, "workspaces.filter"), "Mac filter") }]) },
                  expect: "MacBook Pro", timeout: 10, hold: 0.8),
        ])
    }

    // MARK: Workspaces page states on the live path

    @MainActor
    func testLiveWorkspaces() {
        lane([
            Scene(id: "workspaces-first-launch-loading", args: Self.list, faults: "live=fresh,svc=hang", expect: "Loading workspaces", timeout: 25),
            Scene(id: "workspaces-first-launch-offline", args: Self.list, faults: "live=fresh,svc=hang,net=offline",
                  expect: "Waiting for a connection", timeout: 25),
            Scene(id: "workspaces-first-launch-mac-starting", args: Self.list, faults: "live=fresh,daemon=starting", expect: "Starting cmux on", timeout: 40),
            Scene(id: "workspaces-handoff-placeholders", args: Self.list, faults: "live=fresh,link=slow:40",
                  reach: { _ in C.pause(2.5); return nil }, expect: "Loading workspaces", timeout: 10, hold: 0),
            Scene(id: "workspaces-load-failed-offline", args: Self.list, faults: "live=fresh,svc=fail,net=offline",
                  expect: "This iPhone is offline", timeout: 30),
            Scene(id: "workspaces-load-failed-service", args: Self.list, faults: "live=fresh,svc=fail", expect: "Couldn't load workspaces", timeout: 30),
            Scene(id: "workspaces-refresh-failed-last-known", args: Self.list, faults: "live=on,svc=fail,link=fail", expect: "Couldn't refresh", timeout: 40),
            Scene(id: "workspaces-no-macs-connect", args: Self.list, faults: "live=fresh,macs=none", expect: "Connect your Mac", timeout: 30),
            Scene(id: "workspaces-mac-offline-reason", args: Self.list, faults: "live=on,link=fail,macs=asleep", expect: "asleep", timeout: 30),
            Scene(id: "mac-offline-copy", args: Self.list, faults: "live=on,link=fail,macs=quit", expect: "isn't open", timeout: 30),
        ])
    }

    @MainActor
    func testLiveScoped() {
        lane([
            Scene(id: "workspaces-scoped-failed", args: Self.list, faults: "live=fresh,daemon=mute",
                  reach: { app in Self.filter(app, to: "mac-studio", after: 2) }, expect: "Can't connect to", timeout: 30, after: Self.unfilter),
            // Filtered to the MacBook Pro, whose kept list is empty: its first dial is refused and the
            // redial never answers, so the page waits on the link (no skeleton: the list is known).
            Scene(id: "workspaces-scoped-connecting", args: Self.list, faults: "live=on,macs=two,link=failhang,seed=mbp-empty",
                  reach: { app in Self.filter(app, to: "mbp", after: 2) }, expect: "Connecting to", timeout: 30, after: Self.unfilter),
            Scene(id: "workspaces-scoped-others-mac", args: Self.list, faults: "live=fresh,macs=teammate",
                  reach: { app in Self.filter(app, to: "mac-studio", after: 2) }, expect: "belongs to a teammate", timeout: 25, after: Self.unfilter),
            // Home's list over kept rows when the Mac's Home channel does not open.
            Scene(id: "banner-refresh-failed", args: ["-cmux-mobile-tab", "home"], faults: "live=on,chief=fail", expect: "Couldn't refresh", timeout: 60),
            Scene(id: "chats-unavailable", args: ["-cmux-mobile-settings-page", "transport", "-cmux-mobile-transport-details", "YES"],
                  faults: "live=on", reach: { app in C.pause(25); return C.scrollDown(app, times: 4) }, expect: "Chats:", timeout: 60),
            Scene(id: "mac-folders-errors", args: Self.list + ["-cmux-mobile-reset-folder-access"], faults: "live=on,folders=garbage",
                  reach: { app in
                      C.steps([
                          { C.pause(3); return nil },
                          { C.longPress(C.any(app, "workspaces.new"), "New Workspace button") },
                          { C.tap(C.label(app, contains: "Browse Folders"), "Browse Folders…") },
                          { Self.allowFolders(app, required: false) },
                      ])
                  }, expect: "Couldn't read the folders", timeout: 30),
            Scene(id: "service-failures", args: ["-cmux-mobile-settings-page", "devices"], faults: "live=on,svc=delete-fail", reach: { app in
                C.steps([
                    { C.swipeLeft(C.any(app, "settings.pairedMacs.mac-studio"), "Mac Studio row") },
                    { C.tap(app.buttons["Remove"].firstMatch, "Remove") },
                    { C.tap(app.alerts.firstMatch.buttons["Remove"], "Remove confirm", timeout: 5) },
                ])
            }, expect: "Couldn't remove", timeout: 15),
        ])
    }

    // MARK: Workspaces list in mock mode

    @MainActor
    func testMockList() {
        lane([
            Scene(id: "toast-updating-workspaces", args: Self.list, faults: "maclist=hang", expect: "Updating", timeout: 25),
            Scene(id: "workspaces-empty-all", args: Self.list + ["-cmux-mobile-mock-no-workspaces", "YES"], expect: "No workspaces"),
            Scene(id: "workspaces-search-empty", args: Self.list, reach: { app in
                C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) }, { app.swipeDown(); return nil },
                         { C.showKeyboard(app, field: app.searchFields.firstMatch, "search field") }, { app.typeText("zzqqxx"); return nil }])
            }, expect: "No Results"),
            Scene(id: "workspaces-all-macs-offline-note", args: Self.list + ["-cmux-mobile-mock-macs-offline", "YES"], expect: "Your Macs are offline"),
            Scene(id: "workspaces-offline-fold", args: Self.list, faults: "mac.mbp.offline=sleep", reach: { app in
                C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) }, { C.scrollDown(app, times: 2) },
                         { C.tap(C.any(app, "workspaces.fold.mbp"), "offline Mac fold") }])
            }, expect: "MacBook Pro"),
            Scene(id: "workspaces-offline-workspace-alert", args: Self.list, reach: { app in
                C.steps([
                    { C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) },
                    { C.scrollDown(app, times: 2) },
                    { C.tap(C.any(app, "workspaces.fold.mbp"), "offline Mac fold") },
                    { C.scrollDown(app, times: 2) },
                    { C.tap(app.buttons["workspace.row.ws-zed"], "ws-zed row") },
                ])
            }, expect: "is offline"),
            Scene(id: "workspaces-scoped-offline", args: Self.list + ["-cmux-mobile-mock-no-workspaces", "YES"],
                  reach: { app in Self.filter(app, to: "mbp") }, expect: "is offline", after: Self.unfilter),
            Scene(id: "workspaces-scoped-empty", args: Self.list + ["-cmux-mobile-mock-no-workspaces", "YES"],
                  reach: { app in Self.filter(app, to: "mac-studio") }, expect: "No workspaces on", after: Self.unfilter),
            Scene(id: "workspace-row-working", args: Self.list, expect: "is working", timeout: 30),
            Scene(id: "workspaces-pull-to-refresh", args: Self.list, env: ["CMUX_MOBILE_LIST_REFRESH_SECONDS": "60"], reach: { app in
                guard app.buttons["workspace.row.ws-cmux"].waitForExistence(timeout: 30) else { return "no rows" }
                let row = app.buttons["workspace.row.ws-cmux"]
                row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                    .press(forDuration: 0.05, thenDragTo: row.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 9)))
                C.pause(1)
                return nil
            }, hold: 0),
            Scene(id: "workspaces-new-creating", args: Self.list + ["-cmux-mobile-mock-create-delay", "60"], reach: { app in
                C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) },
                         { C.tap(C.any(app, "workspaces.new"), "New Workspace") }, { C.pause(2.5); return nil }])
            }),
            Scene(id: "workspace-create-failure-toast", args: Self.list + ["-cmux-mobile-lose-next-create"], reach: { app in
                C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) },
                         { C.tap(C.any(app, "workspaces.new"), "New Workspace") }])
            }, expect: "Couldn't create a workspace", timeout: 15),
        ])
    }

    // MARK: Start cmux, toasts and the team sidebar in mock mode

    static let standby = ["-cmux-mobile-mock-macs-offline", "YES", "-cmux-mobile-mock-no-workspaces", "YES", "-cmux-mobile-mock-mac-standby"]

    @MainActor
    func testMockStartAndShell() {
        let start: @MainActor (XCUIApplication) -> String? = { app in C.tap(app.buttons["Start cmux"].firstMatch, "Start cmux", timeout: 20) }
        lane([
            Scene(id: "workspaces-start-cmux-available", args: Self.list + Self.standby + ["starts"], expect: "Start cmux"),
            Scene(id: "workspaces-start-cmux-starting", args: Self.list + Self.standby + ["never"], reach: start, expect: "Starting cmux on"),
            Scene(id: "workspaces-start-cmux-failed", args: Self.list + Self.standby + ["refuses"], reach: start, expect: "didn't start", timeout: 15),
            Scene(id: "mac-start-states", args: Self.list + Self.standby + ["busy"], reach: start, expect: "didn't start", timeout: 15),
            Scene(id: "toast-agent-chat-unavailable", args: Self.list + ["-cmux-mobile-run-intent", "new-agent-chat", "-cmux-mobile-mock-macs-offline", "YES"],
                  expect: "agent chat", timeout: 45),
            // A cmux link to a tab no Mac lists, opened through the system as a tapped link is.
            Scene(id: "toast-link-not-found", args: ["-cmux-mobile-tab", "home"], reach: { app in
                C.pause(5)
                app.open(URL(string: "cmux-dev://tab/tab_ffffffffffffffffffffffffffffffff")!)
                return nil
            }, expect: "Couldn't find that link", timeout: 45, hold: 0.3),
            Scene(id: "toast-notification-route-failed", args: ["-cmux-mobile-tab", "home"], faults: "route.open=mac-studio/ws-gone/t-gone",
                  expect: "Couldn't open that", timeout: 30),
            Scene(id: "toast-team-errors", args: Self.list + ["-cmux-mobile-sidebar-open"], faults: "invite.link=fail",
                  reach: { app in C.tap(C.any(app, "sidebar.invite"), "Invite") }, expect: "Couldn't create an invite link"),
            Scene(id: "sidebar-teams-loading", args: Self.list + ["-cmux-mobile-sidebar-open"], faults: "teams.load=hang",
                  expectID: "sidebar.teams.loading"),
            Scene(id: "sidebar-no-teams", args: Self.list + ["-cmux-mobile-sidebar-open"], faults: "teams.load=empty", expect: "No teams"),
            Scene(id: "user-facing-generic", args: Self.list, faults: "agents.catalog=raw", reach: { app in
                C.steps([{ C.tap(C.any(app, "workspaces.newTask"), "New Task", timeout: 30) },
                         { C.tap(C.label(app, contains: "Couldn't load agents"), "Couldn't load agents chip", timeout: 10) }])
            }, expect: "Something went wrong", timeout: 15, hold: 0.8),
            Scene(id: "sidebar-invite-fetching", args: Self.list + ["-cmux-mobile-sidebar-open"], faults: "invite.link=slow",
                  reach: { app in C.steps([{ C.tap(C.any(app, "sidebar.invite"), "Invite") }, { C.pause(1.2); return nil }]) }, hold: 0),
        ])
    }

    // MARK: A workspace's page

    @MainActor
    func testWorkspacePage() {
        let oneAtATime = Self.list + ["-cmux-mobile-mock-create-delay", "30", "-cmuxMobile.settings.horizontalTabs", "<false/>", "-devswitch.tabs.newTabNow", "off"]
        let quickOpen = Self.list + ["-cmux-mobile-mock-create-delay", "5", "-cmuxMobile.settings.horizontalTabs", "<false/>", "-devswitch.tabs.newTabNow", "off"]
        let newTerminal: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ C.tap(app.buttons["New"].firstMatch, "New") }, { C.tap(C.label(app, contains: "New Terminal"), "New Terminal") }])
        }
        lane([
            Scene(id: "workspace-tab-opening-toast", args: oneAtATime, reach: { app in
                C.steps([{ Self.openCmux(app) }, { C.tap(app.buttons["Tabs"].firstMatch, "Tabs") }, { newTerminal(app) }])
            }, expect: "Opening a terminal", timeout: 10),
            // Close Tab on a workspace the Mac no longer has (`tabs.fail=gone`).
            Scene(id: "workspace-tab-action-failed", args: oneAtATime, faults: "tabs.fail=gone", reach: { app in
                C.steps([{ Self.openZsh(app) }, { Self.palette(app, "Close Tab", row: "Close Tab") }])
            }, expect: "no longer on", timeout: 15),
            Scene(id: "workspace-page-notice-terminal", args: Self.list + ["-cmux-mobile-mock-mac-terminals", "offline"], reach: { app in
                C.steps([{ Self.openCmux(app) }, { C.tap(app.buttons["Tabs"].firstMatch, "Tabs") },
                         { C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'zsh'")).firstMatch, "zsh card") }])
            }, expect: "offline", timeout: 20),
            Scene(id: "terminal-chat-face-opening", args: Self.list + ["-cmuxMobile.settings.terminalChatToggle", "YES"],
                  env: ["CMUX_MOBILE_MOCK_TERMINAL_AGENTS": "1"], faults: "terminalChat.open=hang", reach: { app in
                C.steps([{ C.tap(app.buttons["workspace.row.ws-term-claude"], "ws-term-claude row", timeout: 30) }, { C.pause(2); return nil },
                         { Self.pageMenu(app) },
                         {
                             // The phone keeps the face it showed last (KeptTerminalChats): back to the terminal first.
                             guard !C.label(app, contains: "Show Chat").waitForExistence(timeout: 2) else { return nil }
                             return C.steps([{ Self.menuItem(app, "Show Terminal") }, { C.pause(1.5); return nil }, { Self.pageMenu(app) }])
                         },
                         { Self.menuItem(app, "Show Chat") }])
            }, expect: "Opening chat", timeout: 15),
            Scene(id: "screens-loading", args: Self.list, env: ["CMUX_MOBILE_MOCK_STRIP": "1"], faults: "mac.events=on,maclist=hang", reach: { app in
                C.steps([{ C.tap(app.buttons["workspace.row.ws-strip"], "ws-strip row", timeout: 30) }, { C.pause(1.5); return nil },
                         { Self.pageMenu(app) }, { Self.menuItem(app, "Screens") }, { C.pause(1); Self.macEvent("clear-layout"); return nil }])
            }, expect: "Loading screens", timeout: 15),
            Scene(id: "screens-empty", args: Self.list, env: ["CMUX_MOBILE_MOCK_STRIP": "1"], faults: "mac.events=on", reach: { app in
                C.steps([{ C.tap(app.buttons["workspace.row.ws-strip"], "ws-strip row", timeout: 30) }, { C.pause(1.5); return nil },
                         { Self.pageMenu(app) }, { Self.menuItem(app, "Screens") }, { C.pause(1); Self.macEvent("clear-layout"); return nil }])
            }, expect: "No Screens Yet", timeout: 15),
            Scene(id: "panes-loading", args: Self.list, env: ["CMUX_MOBILE_MOCK_STRIP": "1"], faults: "mac.events=on,maclist=hang", reach: { app in
                C.steps([{ C.tap(app.buttons["workspace.row.ws-strip"], "ws-strip row", timeout: 30) }, { C.pause(1.5); return nil },
                         { Self.pageMenu(app) }, { Self.menuItem(app, "Panes") }, { C.pause(1); Self.macEvent("clear-layout"); return nil }])
            }, expect: "Loading panes", timeout: 15),
            Scene(id: "panes-empty", args: Self.list, env: ["CMUX_MOBILE_MOCK_STRIP": "1"], faults: "mac.events=on", reach: { app in
                C.steps([{ C.tap(app.buttons["workspace.row.ws-strip"], "ws-strip row", timeout: 30) }, { C.pause(1.5); return nil },
                         { Self.pageMenu(app) }, { Self.menuItem(app, "Panes") }, { C.pause(1); Self.macEvent("clear-layout"); return nil }])
            }, expect: "No Panes Yet", timeout: 15),
            Scene(id: "tab-group-gone", args: oneAtATime, faults: "mac.events=on", reach: { app in
                C.steps([{ Self.openZsh(app) }, { Self.palette(app, "New Tab Group", row: "New Tab Group") }, { C.pause(1.5); return nil },
                         { Self.palette(app, "Tab Group", row: "Tab Group:") }, { C.pause(1); Self.macEvent("drop-groups"); return nil }])
            }, expect: "No Tab Group", timeout: 10),
            Scene(id: "move-tab-no-workspaces", args: oneAtATime, faults: "mac.events=on", reach: { app in
                C.steps([{ Self.openZsh(app) }, { Self.palette(app, "Move Tab to Workspace", row: "Move Tab to Workspace") },
                         { C.pause(1); Self.macEvent("drop-others"); return nil }])
            }, expect: "No Other Workspaces", timeout: 10),
            // Search Tabs… (the palette's tab search): a query no tab matches.
            Scene(id: "command-palette-empty", args: oneAtATime, reach: { app in
                C.steps([{ Self.openZsh(app) }, { Self.palette(app, "Search Tabs", row: "Search Tabs") },
                         { C.wait(app.navigationBars["Search Tabs"], "Search Tabs", timeout: 8) },
                         { C.showKeyboard(app, field: app.searchFields.firstMatch, "tab search") }, { app.typeText("zzqqxx"); return nil }])
            }, expect: "No Results", timeout: 10),
            // Last of the page's scenes: a second New Terminal while the first still opens (the app
            // can stall here under the UI test's queries, which would end the method).
            // The refusal shows once the first's "Opening…" ends (a 5 s create) and stays 4 s.
            Scene(id: "workspace-tab-still-opening", args: quickOpen, reach: { app in
                C.steps([{ Self.openCmux(app) }, { C.tap(app.buttons["Tabs"].firstMatch, "Tabs") },
                         {
                             // The second pick taps where the first one's controls were (no query while
                             // the overview changes), 3.5 s into the 5 s create.
                             let new = app.buttons["New"].firstMatch
                             guard new.waitForExistence(timeout: 15) else { return "no New" }
                             let origin = app.coordinate(withNormalizedOffset: .zero)
                             let newAt = CGVector(dx: new.frame.midX, dy: new.frame.midY)
                             origin.withOffset(newAt).tap()
                             let item = C.label(app, contains: "New Terminal")
                             guard item.waitForExistence(timeout: 5) else { return "no New Terminal" }
                             let itemAt = CGVector(dx: item.frame.midX, dy: item.frame.midY)
                             origin.withOffset(itemAt).tap()
                             C.pause(2.5)
                             origin.withOffset(newAt).tap()
                             C.pause(1)
                             origin.withOffset(itemAt).tap()
                             return nil
                         }])
            }, expect: "Still opening", timeout: 10, hold: 0),
        ])
    }

    // MARK: Icon picker and the Mac folder browser

    @MainActor
    func testIconsAndFolders() {
        let setIcon: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([{ C.longPress(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") }, { C.scrollDown(app) },
                     { C.tap(app.buttons["Appearance"].firstMatch, "Appearance") }, { C.tap(C.label(app, contains: "Set Icon"), "Set Icon…") }])
        }
        let browse: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([
                { C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) },
                { C.longPress(C.any(app, "workspaces.new"), "New Workspace button") },
                { C.tap(C.label(app, contains: "Browse Folders"), "Browse Folders…") },
                { Self.allowFolders(app, required: true) },
            ])
        }
        let folders = Self.list + ["-cmux-mobile-reset-folder-access"]
        lane([
            Scene(id: "icon-picker-loading", args: Self.list, faults: "icons.catalog=hang",
                  reach: { app in C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) }, { setIcon(app) }]) },
                  expectID: "iconPicker", hold: 1),
            Scene(id: "icon-picker-no-symbols", args: Self.list, faults: "icons.catalog=empty",
                  reach: { app in C.steps([{ C.wait(app.buttons["workspace.row.ws-cmux"], "rows", timeout: 30) }, { setIcon(app) }]) },
                  expect: "No Symbols"),
            Scene(id: "folders-loading", args: folders, faults: "folders.list=hang", reach: { app in
                C.steps([{ browse(app) }, { C.pause(2); return nil }])
            }, expectID: "folders.sheet"),
            Scene(id: "folders-error", args: folders, faults: "folders.list=unreadable", reach: browse, expect: "Open This Folder", timeout: 25),
            Scene(id: "folders-empty", args: folders, reach: { app in
                C.steps([{ browse(app) }, { C.tap(C.any(app, "folders.row.Developer"), "Developer") }, { C.tap(C.any(app, "folders.row.cmux"), "cmux") },
                         { C.tap(C.any(app, "folders.row.Packages"), "Packages") }, { C.tap(C.any(app, "folders.row.iOS"), "iOS") }])
            }, expect: "Empty Folder"),
        ])
    }
}
