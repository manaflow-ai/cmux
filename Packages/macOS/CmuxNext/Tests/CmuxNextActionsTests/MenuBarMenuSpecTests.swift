import AppKit
@testable import CmuxNextActions
import Testing

/// The menu bar menu (user 2026-10-27: "make cmux-next menubar, be inspired by raycast ... we have
/// discord instead of slack, we have @cmux now ... add like sign in too"): its rows, in order, for
/// each state, and the NSMenu the builder makes from them.
@MainActor
struct MenuBarMenuSpecTests {
    private static func ids(_ items: [MenuBarMenuSpec.Item]) -> [String] {
        items.map {
            switch $0 {
            case .separator: "-"
            case .info(let text, _, _): "info:\(text)"
            case .action(let id, _, _): id.rawValue
            case .setting(let text, let key, _): "setting:\(key):\(text)"
            case .header(let title): "header:\(title)"
            case .chat(let chat): "chat:\(chat.id)"
            case .command(let command, _, _): "command:\(command)"
            case .sessionAction(let id, let session, _, _): "\(id.rawValue)@\(session)"
            case .computerUse(let app, _, _): "computerUse:\(app ?? "")"
            }
        }
    }

    private static let everything: (ActionID) -> Bool = { _ in true }

    /// Signed out: Sign In first, then Raycast's order with cmux's rows; Discord, X and GitHub
    /// as the community rows (no Slack); Settings near the end and Quit last.
    @Test func signedOutOrder() {
        let ids = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(), isBound: Self.everything))
        #expect(ids == [
            "palette.auth.signIn", "-",
            "showMainWindow", "newTab", "home.show", "home.messageChiefPet", "palette.quickAgentChat", "-",
            "sendFeedback", "help.documentation", "help.troubleshooting", "-",
            "help.discord", "help.followOnX", "help.github", "updates.whatsNew", "-",
            "about", "palette.checkForUpdates", "openSettings", "-",
            "help.revealLogs", "help.copyLogs", "-",
            "quit",
        ])
        #expect(!ids.contains { $0.lowercased().contains("slack") })
    }

    /// Signed out on a dev build: the line under Sign In names the backend it signs in to (Leo: "why
    /// is the stuff so weird to log in to dev builds?"); signed in, no such line.
    @Test func signInNamesItsBackend() {
        let line = "Signs in to Development backend · dev-abc.cmux.dev"
        let signedOut = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(signInBackend: line), isBound: Self.everything))
        #expect(Array(signedOut.prefix(3)) == ["palette.auth.signIn", "info:\(line)", "-"])
        let signedIn = MenuBarMenuState(account: .init(lines: ["Ada"]), signInBackend: line)
        #expect(!Self.ids(MenuBarMenuSpec().items(for: signedIn, isBound: Self.everything)).contains("info:\(line)"))
    }

    /// Signed in: who it is on top (the first line with the avatar), the team row, Sign Out
    /// above Quit, and no Sign In.
    @Test func signedInShowsWhoAndSignOut() throws {
        let state = MenuBarMenuState(account: .init(lines: ["Ada Lovelace", "ada@example.com"], team: "Manaflow"))
        let items = MenuBarMenuSpec().items(for: state, isBound: Self.everything)
        let ids = Self.ids(items)
        #expect(Array(ids.prefix(4)) == ["info:Ada Lovelace", "info:ada@example.com", "openTeamPicker", "-"])
        #expect(items.first == .info("Ada Lovelace", symbol: nil, avatar: true))
        #expect(items[1] == .info("ada@example.com", symbol: nil, avatar: false))
        #expect(items[2] == .action("openTeamPicker", title: "Manaflow", symbol: "person.2"))
        #expect(Array(ids.suffix(2)) == ["palette.auth.signOut", "quit"])
        #expect(!ids.contains("palette.auth.signIn"))
    }

    /// Agents that work show a line; agents that wait show a row that jumps to them. Neither shows at 0.
    @Test func agentStatus() throws {
        let busy = MenuBarMenuSpec().items(for: MenuBarMenuState(agentsWorking: 3, agentsNeedingInput: 1), isBound: Self.everything)
        let ids = Self.ids(busy)
        let start = try #require(ids.firstIndex(of: "-")) + 1
        #expect(Array(ids[start..<start + 3]) == ["info:Agents working: 3", "agent.jumpToNextNeedingInput", "-"])
        let jump = busy[start + 1]
        #expect(jump == .action("agent.jumpToNextNeedingInput", title: "Needs input: 1", symbol: "exclamationmark.bubble"))

        let idle = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(), isBound: Self.everything))
        #expect(!idle.contains("agent.jumpToNextNeedingInput"))
        #expect(!idle.contains { $0.hasPrefix("info:") })
    }

    /// While cmux keeps the Mac awake the agents section says so first, with the terminal commands that
    /// count; with no hold there is no line.
    @Test func keepingAwakeLeadsTheAgentsSection() throws {
        let state = MenuBarMenuState(agentsWorking: 2, keepingAwake: .init(commands: 1, setting: "sessions.keepAwake"))
        let items = MenuBarMenuSpec().items(for: state, isBound: Self.everything)
        let ids = Self.ids(items)
        let start = try #require(ids.firstIndex(of: "-")) + 1
        #expect(Array(ids[start..<start + 4]) == ["setting:sessions.keepAwake:Keeping Mac awake", "info:Commands running: 1", "info:Agents working: 2", "-"])
        #expect(items[start] == .setting("Keeping Mac awake", key: "sessions.keepAwake", symbol: "cup.and.saucer"))

        let agentsOnly = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(agentsWorking: 1, keepingAwake: .init(setting: "sessions.keepAwake")), isBound: Self.everything))
        #expect(agentsOnly.contains("setting:sessions.keepAwake:Keeping Mac awake"))
        #expect(!agentsOnly.contains { $0.hasPrefix("info:Commands running") })

        // Phones hold: the line opens their setting. The Keep Mac Awake action alone: a plain line.
        let phone = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(keepingAwake: .init(setting: "phone.keepAwake")), isBound: Self.everything))
        #expect(phone.contains("setting:phone.keepAwake:Keeping Mac awake"))
        let manual = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(keepingAwake: .init()), isBound: Self.everything))
        #expect(manual.contains("info:Keeping Mac awake"))

        let none = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(agentsWorking: 1), isBound: Self.everything))
        #expect(!none.contains { $0.hasPrefix("setting:sessions.keepAwake") })
    }

    /// A downloaded update: Restart to Update (the install path, run only on this click) takes
    /// Check for Updates' place.
    @Test func updateReadyOffersRestart() throws {
        let items = MenuBarMenuSpec().items(for: MenuBarMenuState(updateReady: true), isBound: Self.everything)
        let ids = Self.ids(items)
        #expect(!ids.contains("palette.checkForUpdates"))
        let index = try #require(ids.firstIndex(of: "palette.applyUpdateIfAvailable"))
        #expect(ids[index - 1] == "about")
        #expect(items[index] == .action("palette.applyUpdateIfAvailable", title: "Restart to Update", symbol: "arrow.down.circle.fill"))
    }

    /// Rows whose action the build does not bind are left out; a section left empty leaves no
    /// separator, and none starts or ends the menu.
    @Test func unboundRowsAndEmptySectionsAreLeftOut() {
        let bound: Set<ActionID> = ["showMainWindow", "help.discord", "quit"]
        let ids = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(), isBound: { bound.contains($0) }))
        #expect(ids == ["showMainWindow", "-", "help.discord", "-", "quit"])
    }

    /// Keeping Mac awake is one click from its setting: the row runs Settings… at sessions.keepAwake,
    /// enabled, with no shortcut, beside Settings… itself.
    @Test func keepingAwakeOpensItsSetting() throws {
        let registry = ActionRegistry.standard()
        registry.bind("openSettings") {}
        let menu = NSMenu()
        MenuBarMenuBuilder(registry: registry).fill(menu, state: MenuBarMenuState(keepingAwake: .init(setting: "sessions.keepAwake")))
        let row = try #require(menu.items.first { $0.identifier?.rawValue == "cmux.setting.sessions.keepAwake" })
        #expect(row.title == "Keeping Mac awake")
        #expect(row.keyEquivalent.isEmpty)
        #expect(row.action != nil)
        let run = try #require(ActionRegistry.menuRun(of: row))
        #expect(run.id == "openSettings")
        #expect(run.arguments == ["setting": .string("sessions.keepAwake")])
        #expect(menu.items.filter { $0.identifier?.rawValue == "cmux.action.openSettings" }.count == 1)
    }

    /// The builder: registry rows with their ids, a disabled info line, the global key on Open cmux.
    @Test func builderMakesRegistryRows() throws {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["showMainWindow", "help.discord", "help.followOnX", "openSettings", "quit"] { registry.bind(id) {} }
        let menu = NSMenu()
        MenuBarMenuBuilder(registry: registry).fill(menu, state: MenuBarMenuState(agentsWorking: 2, showsGlobalKey: true))
        let ids = menu.items.map { $0.isSeparatorItem ? "-" : ($0.identifier?.rawValue ?? $0.title) }
        #expect(ids == ["Agents working: 2", "-", "cmux.action.showMainWindow", "-", "cmux.action.help.discord",
                        "cmux.action.help.followOnX", "-", "cmux.action.openSettings", "-", "cmux.action.quit"])
        #expect(menu.items[0].isEnabled == false)
        let open = try #require(menu.items.first { $0.identifier?.rawValue == "cmux.action.showMainWindow" })
        #expect(open.title == "Open cmux")
        #expect(open.keyEquivalent == ".")
        #expect(open.keyEquivalentModifierMask == [.control, .option, .command])
        #expect(open.image != nil)
        let discord = try #require(menu.items.first { $0.identifier?.rawValue == "cmux.action.help.discord" })
        #expect(discord.title == "Join the cmux Discord")
        #expect(ActionRegistry.menuRun(of: discord) == nil, "a plain row runs its id")
        #expect(discord.representedObject as? String == "help.discord")
        let x = try #require(menu.items.first { $0.identifier?.rawValue == "cmux.action.help.followOnX" })
        #expect(x.title == "Follow @cmux on X")
        let settings = try #require(menu.items.first { $0.identifier?.rawValue == "cmux.action.openSettings" })
        #expect(settings.keyEquivalent == ",")

        // Filling again (each open) replaces the rows instead of adding to them.
        MenuBarMenuBuilder(registry: registry).fill(menu, state: MenuBarMenuState())
        #expect(!menu.items.contains { $0.title.hasPrefix("Agents working") })
        #expect(menu.items.filter { $0.identifier?.rawValue == "cmux.action.quit" }.count == 1)
    }

    /// User 2026-11-06 ("for our computer use i imagine w'll also want to maybe have something
    /// similar to this in our top right menu button situation"): Computer Use on top, then the
    /// Unread and Running chats under their headers, each capped with More…, before the account.
    @Test func computerUseThenUnreadThenRunningOnTop() throws {
        let chats = (1...10).map { MenuBarMenuState.Chat(id: "c\($0)", title: "Chat \($0)", harness: "codex") }
        let state = MenuBarMenuState(computerUse: .init(sessions: [
                                         .init(id: "s1", agent: "Claude Code", appName: "Calculator", bundleID: "com.apple.calculator", acting: true),
                                         .init(id: "s2", agent: "Codex"),
                                     ]),
                                     unread: .init(Array(chats.prefix(2))), running: .init(chats))
        // The pinned app FFI may predate the Active section (its header and New Agent Chat after
        // the list, cmux-action-catalog `chat_rows`): both read the same until the re-pin.
        let items = MenuBarMenuSpec().items(for: state, isBound: Self.everything).filter { $0 != .action("palette.newAgentChat", title: nil, symbol: "square.and.pencil") }
        let ids = Self.ids(items).map { $0 == "header:Active" ? "header:Running" : $0 }
        #expect(Array(ids.prefix(16)) == [
            "computerUse:Calculator", "-",
            "header:Unread", "chat:c1", "chat:c2", "-",
            "header:Running", "chat:c1", "chat:c2", "chat:c3", "chat:c4", "chat:c5", "chat:c6", "chat:c7", "chat:c8", "search.chats",
        ])
        #expect(ids[16] == "-" && ids[17] == "palette.auth.signIn")
        #expect(items[15] == .action("search.chats", title: "More…", symbol: "ellipsis"))
        guard case .computerUse(_, let bundleID, let sub) = items[0] else { throw CancellationError() }
        #expect(bundleID == "com.apple.calculator")
        // Per agent session (user 2026-11-09): its line (who, on which app; acting now or not), then
        // Stop, Show Cursor and Show Window for that agent; then the rows for every agent. No Take
        // Over: the person takes over by using the mouse or keyboard.
        #expect(Self.ids(sub) == [
            "info:Claude Code in Calculator", "computerUseStop@s1", "command:computerUseShowCursor(\"s1\")", "computerUseFocus@s1", "-",
            "info:Codex", "computerUseStop@s2", "command:computerUseShowCursor(\"s2\")", "computerUseFocus@s2", "-",
            "computerUseFocusCallingTerminal", "computerUseStop", "-", "agentActivity.open",
        ])
        #expect(sub[0] == .info("Claude Code in Calculator", symbol: "cursorarrow.motionlines", avatar: false))
        #expect(sub[1] == .sessionAction("computerUseStop", session: "s1", title: "Stop", symbol: "stop.circle"))
        #expect(sub[2] == .command(.computerUseShowCursor("s1"), title: "Show Cursor", symbol: "scope"))
        #expect(sub[3] == .sessionAction("computerUseFocus", session: "s1", title: "Show Window", symbol: "macwindow"))
        #expect(sub[5] == .info("Codex", symbol: "cursorarrow", avatar: false))
        #expect(sub[11] == .action("computerUseStop", title: "Stop All Agents", symbol: "stop.circle"))
        let many = MenuBarMenuState(computerUse: .init(sessions: (1...8).map { .init(id: "s\($0)", appName: "App \($0)") }))
        guard case .computerUse(let app, _, let manySub) = MenuBarMenuSpec().items(for: many, isBound: Self.everything)[0] else {
            throw CancellationError()
        }
        #expect(app == "App 1")
        #expect(manySub.filter { if case .info = $0 { true } else { false } }.count == MenuBarMenuSpec.computerUseSessionLimit)
        guard case .computerUse(_, _, let anonymous) = MenuBarMenuSpec().items(for: MenuBarMenuState(computerUse: .init(sessions: [.init(id: "x")])), isBound: Self.everything)[0] else {
            throw CancellationError()
        }
        #expect(anonymous[0] == .info("An agent", symbol: "cursorarrow", avatar: false))
    }

    /// No Computer Use (off or not set up) and no chats: none of the new rows. Computer Use on with
    /// nothing driving: the row opens Agent Activity and setup.
    @Test func newSectionsHideWhenEmpty() throws {
        let ids = Self.ids(MenuBarMenuSpec().items(for: MenuBarMenuState(), isBound: Self.everything))
        #expect(!ids.contains { $0.hasPrefix("header:") || $0.hasPrefix("chat:") || $0.hasPrefix("computerUse:") })
        let idle = MenuBarMenuSpec().items(for: MenuBarMenuState(computerUse: .init()), isBound: Self.everything)
        guard case .computerUse(nil, nil, let sub) = idle[0] else { throw CancellationError() }
        #expect(Self.ids(sub) == ["agentActivity.open", "palette.computerUse.setup"])
        // An unbound submenu row leaves no dangling separator.
        let some = MenuBarMenuState(computerUse: .init(session: .init(id: "s")))
        let bound: Set<ActionID> = ["computerUseStop", "quit"]
        guard case .computerUse(_, _, let trimmed) = MenuBarMenuSpec().items(for: some, isBound: { bound.contains($0) })[0] else {
            throw CancellationError()
        }
        #expect(Self.ids(trimmed) == ["info:An agent", "computerUseStop@s", "command:computerUseShowCursor(\"s\")", "-", "computerUseStop"])
    }

    /// `computerUse.floatingPreview` (prototype; user 2026-11-22: "...THE ABILITY TO DRAG IT AROUND AND
    /// FUCKING HIDE IT"): on, the Computer Use submenu shows or hides the floating panel, before
    /// Agent Activity, with or without a session; off, no row.
    @Test func floatingPreviewRowShowsOrHidesThePanel() throws {
        func sub(_ computerUse: MenuBarMenuState.ComputerUse) throws -> [MenuBarMenuSpec.Item] {
            guard case .computerUse(_, _, let sub) = MenuBarMenuSpec().items(for: MenuBarMenuState(computerUse: computerUse),
                                                                            isBound: Self.everything)[0] else { throw CancellationError() }
            return sub
        }
        #expect(Self.ids(try sub(.init(floatingPreview: false))) == [
            "command:computerUseFloatingPreview(true)", "agentActivity.open", "palette.computerUse.setup",
        ])
        #expect(try sub(.init(floatingPreview: false))[0]
            == .command(.computerUseFloatingPreview(true), title: "Show Floating Preview", symbol: "pip"))
        let running = try sub(.init(sessions: [.init(id: "s1", appName: "Notes")], floatingPreview: true))
        #expect(Array(Self.ids(running).suffix(2)) == ["command:computerUseFloatingPreview(false)", "agentActivity.open"])
        #expect(running[running.count - 2] == .command(.computerUseFloatingPreview(false), title: "Hide Floating Preview", symbol: "pip.remove"))
        #expect(!Self.ids(try sub(.init(sessions: [.init(id: "s1")]))).contains { $0.contains("FloatingPreview") })
    }

    /// A stopped agent: its line says Stopped, Resume replaces Stop, and it never counts as acting.
    @Test func aStoppedSessionOffersResume() throws {
        let state = MenuBarMenuState(computerUse: .init(sessions: [
            .init(id: "s1", agent: "Claude Code", appName: "Notes", acting: false, stopped: true),
        ]))
        guard case .computerUse(_, _, let sub) = MenuBarMenuSpec().items(for: state, isBound: Self.everything)[0] else {
            throw CancellationError()
        }
        #expect(Self.ids(Array(sub.prefix(4))) == [
            "info:Claude Code in Notes (Stopped)", "command:computerUseResume(\"s1\")", "command:computerUseShowCursor(\"s1\")",
            "computerUseFocus@s1",
        ])
        #expect(sub[0] == .info("Claude Code in Notes (Stopped)", symbol: "stop.circle", avatar: false))
        #expect(sub[1] == .command(.computerUseResume("s1"), title: "Resume", symbol: "play.circle"))
    }

    /// The builder: native section headers, chat rows that run their command with the harness
    /// mark, and the Computer Use row with the driven app as its badge and a submenu.
    @Test func builderMakesChatAndComputerUseRows() throws {
        let registry = ActionRegistry.standard()
        for id: ActionID in ["computerUseStop", "quit"] { registry.bind(id) {} }
        var ran: [MenuBarMenuSpec.Command] = []
        let target = MenuBarCommandTarget { ran.append($0) }
        let mark = NSImage(size: NSSize(width: 14, height: 14))
        let menu = NSMenu()
        let state = MenuBarMenuState(computerUse: .init(session: .init(id: "s1", agent: "Claude Code", appName: "Notes")),
                                     unread: .init([.init(id: "a", title: "Fix the sidebar", harness: "claude-code")]))
        MenuBarMenuBuilder(registry: registry).fill(menu, state: state, commands: target, chatImage: { _ in mark })
        #expect(menu.items[0].title == "Computer Use")
        #expect(menu.items[0].badge?.stringValue == "Notes")
        let sub = try #require(menu.items[0].submenu)
        #expect(sub.items.map(\.title) == ["Claude Code in Notes", "Stop", "Show Cursor", "", "Stop All Agents"])
        #expect(!sub.items[0].isEnabled, "a session line is information, not a command")
        #expect(sub.items[1].indentationLevel == 1 && sub.items[2].indentationLevel == 1, "an agent's rows sit under its line")
        let stop = try #require(sub.items[1].representedObject as? ActionMenuPayload)
        #expect(stop.id == "computerUseStop" && stop.arguments["session"] == .string("s1"), "Stop names its agent's session")
        _ = sub.items[2].target?.perform(sub.items[2].action, with: sub.items[2])
        #expect(ran == [.computerUseShowCursor("s1")])
        ran.removeAll()
        #expect(menu.items[2].isSectionHeader && menu.items[2].title == "Unread")
        let chat = menu.items[3]
        #expect(chat.title == "Fix the sidebar" && chat.image === mark)
        _ = chat.target?.perform(chat.action, with: chat)
        #expect(ran == [.openChat("a")])

        // The worker's sessions change while the menu is open: the row is rewritten in place.
        MenuBarMenuBuilder(registry: registry).updateComputerUse(in: menu, .init(session: .init(id: "s2", agent: "Codex")), commands: target)
        #expect(menu.items[0].badge == nil)
        #expect(menu.items[0].submenu?.items.first?.title == "Codex")
        #expect(menu.items[2].title == "Unread", "no other row moves")
    }
}

/// The chat rows (Leo, 2026-12-01: "we need to be able to actually surface the names of the chats
/// and/or workspaces"): the fields the app sends Rust, the row's second line and tooltip, and a
/// chat renamed while the menu is open. What Rust words is checked in cmux-action-catalog's
/// `status_menus` tests (names, fallbacks, middle truncation, 0, 1 and 50 chats).
@MainActor
struct MenuBarChatRowTests {
    /// Every field of a chat reaches Rust; an unset one is left out.
    @Test func chatFieldsReachRust() throws {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let chat = MenuBarMenuState.Chat(id: "c1", title: "fix-login", harness: "claude", harnessName: "Claude Code",
                                         workspace: "leo-workspace", project: "cmux", state: "input", machine: "studio", cloud: true, at: at)
        let json = MenuBarMenuState(running: .init([chat])).json
        let running = try #require(json["running"] as? [String: Any])
        let sent = try #require((running["shown"] as? [[String: Any]])?.first)
        #expect(sent["title"] as? String == "fix-login")
        #expect(sent["workspace"] as? String == "leo-workspace")
        #expect(sent["harnessName"] as? String == "Claude Code")
        #expect(sent["project"] as? String == "cmux")
        #expect(sent["state"] as? String == "input")
        #expect(sent["machine"] as? String == "studio")
        #expect(sent["cloud"] as? Bool == true)
        #expect(sent["at"] as? Double == 1_700_000_000)
        let bare = try #require(((MenuBarMenuState(unread: .init([.init(id: "c2", title: "")])).json["unread"] as? [String: Any])?["shown"]
                as? [[String: Any]])?.first)
        #expect(Set(bare.keys) == ["id", "title"], "no workspace, state or place is sent as empty")
    }

    /// A row shows its name and workspace, then the agent, state and place with the time it
    /// changed; the tooltip holds the whole name. A row with nothing more keeps one line.
    @Test func rowShowsItsSecondLineAndWholeName() {
        let row = NSMenuItem()
        let today = Date()
        MenuBarMenuBuilder.show(.init(id: "c1", title: "fix-the-login-r…-retry · leo-workspace", at: today,
                                      detail: "Claude Code · Waiting on you · This Mac", name: "fix-the-login-redirect-loop-retry"),
                                on: row, image: nil)
        let time = MenuBarMenuBuilder.time(today)
        #expect(row.title == "fix-the-login-r…-retry · leo-workspace")
        #expect(row.identifier == MenuBarMenuBuilder.chatRowIdentifier("c1"))
        if #available(macOS 14.4, *) { #expect(row.subtitle == "Claude Code · Waiting on you · This Mac · \(time)") }
        #expect(row.toolTip == "fix-the-login-redirect-loop-retry\nClaude Code · Waiting on you · This Mac · \(time)")

        let plain = NSMenuItem()
        MenuBarMenuBuilder.show(.init(id: "c2", title: "leo-workspace"), on: plain, image: nil)
        if #available(macOS 14.4, *) { #expect(plain.subtitle == nil) }
        #expect(plain.toolTip == "leo-workspace")
    }

    /// A chat renamed while the menu is open: its row is reworded in place and no other row moves;
    /// a different set of chats asks for a refill instead.
    @Test func chatRenamedWhileTheMenuIsOpen() throws {
        let registry = ActionRegistry.standard()
        registry.bind("quit") {}
        let builder = MenuBarMenuBuilder(registry: registry)
        let menu = NSMenu()
        let before = MenuBarMenuState(unread: .init([.init(id: "a", title: "first name"), .init(id: "b", title: "other")]))
        builder.fill(menu, state: before, commands: MenuBarCommandTarget { _ in })
        let rowsBefore = menu.items.map(\.identifier)
        let a = try #require(menu.items.first { $0.identifier == MenuBarMenuBuilder.chatRowIdentifier("a") })
        #expect(a.title == "first name")

        let renamed = MenuBarMenuState(unread: .init([.init(id: "a", title: "second name"), .init(id: "b", title: "other")]))
        #expect(builder.updateChats(in: menu, state: renamed))
        #expect(a.title == "second name", "the same row, reworded")
        #expect(menu.items.map(\.identifier) == rowsBefore, "no row moves")

        let different = MenuBarMenuState(unread: .init([.init(id: "c", title: "new chat")]))
        #expect(!builder.updateChats(in: menu, state: different), "other chats: the caller refills")
        #expect(a.title == "second name", "a refused update changes nothing")
    }
}
