import Foundation

/// The menu bar menu, top to bottom (user 2026-10-27, after Raycast's menu; user 2026-11-06: "for
/// our computer use i imagine w'll also want to maybe have something similar to this in our top
/// right menu button situation"): Computer Use, the Unread and Running chats, the account, the
/// agents that work or wait, opening cmux, help, cmux's community, the app, logs, then Sign Out
/// and Quit.
///
/// Every fixed row runs a registry action, so the palette, the Help menu and this menu share one
/// path; a chat row is a ``Command`` the App runs on one chat. A row
/// whose action the build does not bind is left out, and so is a section left with no row.
/// The rows are values (``items(for:isBound:)``), so tests read them without AppKit;
/// ``MenuBarMenuBuilder`` turns them into an `NSMenu`. Rust lays them out (cmux-action-catalog
/// `status_menus`, op `menu_bar_items`); this side sends the state and reads the rows back.
public nonisolated struct MenuBarMenuSpec: Sendable {
    /// One row of the menu.
    public enum Item: Sendable, Hashable {
        /// A line that is not a command (who is signed in, how many agents work), with an
        /// optional SF Symbol; `avatar` marks the line that shows the account's picture.
        case info(String, symbol: String?, avatar: Bool)
        /// A registry row: `title` nil keeps the action's own title.
        case action(ActionID, title: String?, symbol: String)
        /// A line that opens Settings at the row `key` names (`openSettings setting:`).
        case setting(String, key: String, symbol: String)
        /// A divider between two sections.
        case separator
        /// A section's title (Unread, Running), a native section header.
        case header(String)
        /// An agent chat: a click opens it in its workspace.
        case chat(MenuBarMenuState.Chat)
        /// A row that runs on one session, not a registry action.
        case command(Command, title: String, symbol: String)
        /// A registry action run on one Computer Use session (its `session` argument), indented
        /// under the session's line.
        case sessionAction(ActionID, session: String, title: String, symbol: String)
        /// The Computer Use row: `app` (its name and bundle id, for the icon) is what it drives,
        /// nil when nothing does; `items` is its submenu.
        case computerUse(app: String?, bundleID: String?, items: [Item])
    }

    /// What a ``Item/command(_:title:symbol:)`` row does.
    public enum Command: Sendable, Hashable {
        /// Opens the chat (an acpmux session id) in its workspace.
        case openChat(String)
        /// Lets a Computer Use session the person stopped act again (the engine's session key).
        case computerUseResume(String)
        /// Rings the session's agent cursor where it is, so the person finds it.
        case computerUseShowCursor(String)
        /// Shows (true) or hides (false) the floating live preview panel (`computerUse.floatingPreview`).
        case computerUseFloatingPreview(Bool)
    }

    /// The most Computer Use sessions the row's submenu names.
    public static let computerUseSessionLimit = 5

    /// The most chats one list shows; the rest are behind More….
    public static let chatLimit = 8

    public init() {}

    /// The rows for `state`, with unbound actions and empty sections left out and one separator
    /// between two sections.
    ///
    /// - Parameters:
    ///   - state: What the menu shows besides its fixed rows.
    ///   - isBound: Whether the build binds an action (`ActionRegistry.action(for:)`).
    /// - Returns: The rows, never starting or ending with a separator.
    public func items(for state: MenuBarMenuState, isBound: (ActionID) -> Bool) -> [Item] {
<<<<<<< Updated upstream
        let request: [String: Any] = [
            "op": "menu_bar_items", "state": state.json, "locale": Bundle.localizedModule.preferredLocalizations.first ?? "",
            "bound": Self.actionIDs.filter { isBound(ActionID(rawValue: $0)) },
=======
        var out: [Item] = []
        for section in sections(for: state) {
            let rows = Self.bound(section, isBound: isBound)
            guard rows.contains(where: { if case .header = $0 { false } else { true } }) else { continue }
            if !out.isEmpty { out.append(.separator) }
            out += rows
        }
        return out
    }

    /// `rows` without unbound actions, in submenus too, and without a separator left at an end
    /// or next to another.
    private static func bound(_ rows: [Item], isBound: (ActionID) -> Bool) -> [Item] {
        var out: [Item] = []
        for row in rows {
            switch row {
            case .action(let id, _, _) where !isBound(id): continue
            case .sessionAction(let id, _, _, _) where !isBound(id): continue
            case .setting where !isBound("openSettings"): continue
            case .computerUse(let app, let bundleID, let items):
                out.append(.computerUse(app: app, bundleID: bundleID, items: bound(items, isBound: isBound)))
            case .separator where out.last == nil || out.last == .separator: continue
            default: out.append(row)
            }
        }
        if out.last == .separator { out.removeLast() }
        return out
    }

    private func sections(for state: MenuBarMenuState) -> [[Item]] {
        let computerUse: [Item] = state.computerUse.map { [Self.computerUse($0)] } ?? []
        let unread = Self.chats(state.unread, header: Self.text("menu.menuBar.unread", "Unread"))
        let running = Self.chats(state.running, header: Self.text("menu.menuBar.running", "Running"))
        var account: [Item] = []
        if let signedIn = state.account {
            for (index, line) in signedIn.lines.enumerated() {
                account.append(.info(line, symbol: nil, avatar: index == 0))
            }
            if let team = signedIn.team { account.append(.action("openTeamPicker", title: team, symbol: signedIn.teamSymbol)) }
        } else {
            account.append(.action("palette.auth.signIn", title: Self.text("menu.menuBar.signIn", "Sign In to cmux…"),
                                   symbol: "person.crop.circle"))
            if let backend = state.signInBackend { account.append(.info(backend, symbol: nil, avatar: false)) }
        }
        var agents: [Item] = []
        if let awake = state.keepingAwake {
            // A click opens the setting behind the hold (user 2026-11-09, on the defaults: "nor sure").
            let title = Self.text("menu.menuBar.keepingAwake", "Keeping Mac awake")
            agents.append(awake.setting.map { .setting(title, key: $0, symbol: "cup.and.saucer") }
                ?? .info(title, symbol: "cup.and.saucer", avatar: false))
            if awake.commands > 0 { agents.append(.info(Self.commandsRunning(awake.commands), symbol: "terminal", avatar: false)) }
        }
        if state.agentsWorking > 0 {
            agents.append(.info(Self.agentsWorking(state.agentsWorking), symbol: "circle.dotted", avatar: false))
        }
        if state.agentsNeedingInput > 0 {
            agents.append(.action("agent.jumpToNextNeedingInput", title: Self.needsInput(state.agentsNeedingInput), symbol: "exclamationmark.bubble"))
        }
        let open: [Item] = [
            .action("showMainWindow", title: Self.text("menu.menuBar.openCmux", "Open cmux"), symbol: "macwindow"),
            .action("newTab", title: nil, symbol: "plus.rectangle.on.rectangle"),
            .action("home.show", title: nil, symbol: "house"),
            .action("home.messageChiefPet", title: nil, symbol: "bubble.left"),
            .action("palette.quickAgentChat", title: nil, symbol: "bubble.left.and.text.bubble.right"),
>>>>>>> Stashed changes
        ]
        return (ActionCatalogRust.call(request)?["items"] as? [Any] ?? []).compactMap(Item.init(row:))
    }

<<<<<<< Updated upstream
    /// Every action a row can run (op `menu_bar_action_ids`), so the registry is asked about these alone.
    private static let actionIDs = ActionCatalogRust.call(["op": "menu_bar_action_ids"])?["ids"] as? [String] ?? []

    static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "ProfileActions", bundle: .localizedModule)
    }
}

nonisolated extension MenuBarMenuSpec.Item {
    /// The row a Rust row holds (one key per row, the header of status_menus.rs), nil when it is not one.
    init?(row: Any) {
        guard let node = row as? [String: Any], node.count == 1, let (tag, body) = node.first else { return nil }
        let fields = body as? [String: Any] ?? [:]
        let string = { (key: String) in fields[key] as? String }
        let title = string("title") ?? "", symbol = string("symbol") ?? ""
        switch tag {
        case "info": self = .info(string("text") ?? "", symbol: string("symbol"), avatar: fields["avatar"] as? Bool ?? false)
        case "action": guard let id = string("id") else { return nil }; self = .action(ActionID(rawValue: id), title: string("title"), symbol: symbol)
        case "setting": self = .setting(string("text") ?? "", key: string("key") ?? "", symbol: symbol)
        case "separator": self = .separator
        case "header": self = .header(body as? String ?? "")
        case "chat": guard let id = string("id") else { return nil }; self = .chat(.init(id: id, title: title, harness: string("harness")))
        case "sessionAction":
            guard let id = string("id"), let session = string("session") else { return nil }
            self = .sessionAction(ActionID(rawValue: id), session: session, title: title, symbol: symbol)
        case "command":
            let target = string("target") ?? ""
            switch string("command") {
            case "openChat": self = .command(.openChat(target), title: title, symbol: symbol)
            case "computerUseResume": self = .command(.computerUseResume(target), title: title, symbol: symbol)
            case "computerUseShowCursor": self = .command(.computerUseShowCursor(target), title: title, symbol: symbol)
            case "computerUseFloatingPreview": self = .command(.computerUseFloatingPreview(target == "true"), title: title, symbol: symbol)
            default: return nil
            }
        case "computerUse":
            self = .computerUse(app: string("app"), bundleID: string("bundleID"),
                                items: (fields["items"] as? [Any] ?? []).compactMap(Self.init(row:)))
        default: return nil
        }
    }
}

nonisolated extension MenuBarMenuState {
    /// The state as `menu_bar_items` reads it (status_menus.rs `MenuBarMenuState`); nil fields are left out.
    var json: [String: Any] {
        func object(_ pairs: [String: Any?]) -> [String: Any] { pairs.compactMapValues { $0 } }
        func chats(_ list: Chats) -> [String: Any] {
            ["shown": list.shown.map { chat in object(["id": chat.id, "title": chat.title, "harness": chat.harness]) }, "more": list.more]
        }
        var out: [String: Any] = [
            "unread": chats(unread), "running": chats(running), "agentsWorking": agentsWorking,
            "agentsNeedingInput": agentsNeedingInput, "updateReady": updateReady, "showsGlobalKey": showsGlobalKey,
        ]
        if let signInBackend { out["signInBackend"] = signInBackend }
        if let account {
            out["account"] = object(["lines": account.lines, "team": account.team, "teamSymbol": account.teamSymbol])
        }
        if let keepingAwake {
            out["keepingAwake"] = object(["commands": keepingAwake.commands, "setting": keepingAwake.setting])
        }
        if let computerUse {
            out["computerUse"] = object(["sessions": computerUse.sessions.map { session in
                object(["id": session.id, "agent": session.agent, "appName": session.appName, "bundleID": session.bundleID,
                        "acting": session.acting, "stopped": session.stopped])
            }, "floatingPreview": computerUse.floatingPreview])
        }
        return out
=======
    /// A chat list under its header, ending with More… (Search Everything) past the cap; empty for none.
    private static func chats(_ chats: MenuBarMenuState.Chats, header: String) -> [Item] {
        guard !chats.shown.isEmpty else { return [] }
        var rows: [Item] = [.header(header)] + chats.shown.map(Item.chat)
        if chats.more > 0 { rows.append(.action("search.chats", title: text("menu.menuBar.more", "More…"), symbol: "ellipsis")) }
        return rows
    }

    /// The Computer Use row and its submenu (user 2026-11-09: "make a menu bar that lets you: stop on
    /// agent's CU (must communicate to agent if stopped), focus on an agents cursor for CU"): per
    /// agent session, its line (who, on which app; acting now, idle or stopped), then Stop (or
    /// Resume once stopped), Show Cursor and Show Window; then Focus Calling Terminal, Stop for every
    /// agent, and Agent Activity. With no session: Agent Activity and setup. There is no Take Over:
    /// the person takes over by using the mouse or keyboard (`computerUse.pauseOnTakeover`).
    private static func computerUse(_ state: MenuBarMenuState.ComputerUse) -> Item {
        guard let newest = state.session else {
            return .computerUse(app: nil, bundleID: nil, items: floatingPreviewRows(state) + [
                .action("agentActivity.open", title: nil, symbol: "cursorarrow.click.2"),
                .action("palette.computerUse.setup", title: nil, symbol: "gear"),
            ])
        }
        var items: [Item] = []
        for session in state.sessions.prefix(computerUseSessionLimit) {
            items += sessionRows(session)
            items.append(.separator)
        }
        items += [
            .action("computerUseFocusCallingTerminal", title: nil, symbol: "terminal"),
            .action("computerUseStop", title: text("menu.menuBar.computerUse.stopAll", "Stop All Agents"), symbol: "stop.circle"),
            .separator,
        ]
        items += floatingPreviewRows(state)
        items.append(.action("agentActivity.open", title: nil, symbol: "cursorarrow.click.2"))
        return .computerUse(app: newest.appName, bundleID: newest.bundleID, items: items)
    }

    /// Show or Hide Floating Preview while `computerUse.floatingPreview` is on (user 2026-11-22:
    /// "WHERE IS THE FUCKING PREVIEW OF THE FUCKING RUNNING SITUATION AND THE ABILITY TO DRAG IT
    /// AROUND AND FUCKING HIDE IT"); nothing while it is off.
    private static func floatingPreviewRows(_ state: MenuBarMenuState.ComputerUse) -> [Item] {
        guard let shown = state.floatingPreview else { return [] }
        return [shown
            ? .command(.computerUseFloatingPreview(false), title: text("menu.menuBar.computerUse.floatingPreview.hide", "Hide Floating Preview"),
                       symbol: "pip.remove")
            : .command(.computerUseFloatingPreview(true), title: text("menu.menuBar.computerUse.floatingPreview.show", "Show Floating Preview"),
                       symbol: "pip")]
    }

    /// One session's line and its rows: Stop or Resume, Show Cursor, Show Window.
    private static func sessionRows(_ session: MenuBarMenuState.ComputerUse.Session) -> [Item] {
        let line = sessionLine(session)
        let symbol = session.stopped ? "stop.circle" : session.acting ? "cursorarrow.motionlines" : "cursorarrow"
        let title = session.stopped
            ? String(localized: "menu.menuBar.computerUse.stoppedLine", defaultValue: "\(line) (Stopped)", table: "ProfileActions", bundle: .localizedModule)
            : line
        let stopOrResume: Item = session.stopped
            ? .command(.computerUseResume(session.id), title: text("menu.menuBar.computerUse.resume", "Resume"), symbol: "play.circle")
            : .sessionAction("computerUseStop", session: session.id, title: text("menu.menuBar.computerUse.stop", "Stop"), symbol: "stop.circle")
        return [
            .info(title, symbol: symbol, avatar: false),
            stopOrResume,
            .command(.computerUseShowCursor(session.id), title: text("menu.menuBar.computerUse.showCursor", "Show Cursor"), symbol: "scope"),
            .sessionAction("computerUseFocus", session: session.id, title: text("menu.menuBar.computerUse.showWindow", "Show Window"),
                           symbol: "macwindow"),
        ]
    }

    /// "Claude Code in Notes", or the one of them the worker knows.
    static func sessionLine(_ session: MenuBarMenuState.ComputerUse.Session) -> String {
        switch (session.agent, session.appName) {
        case let (agent?, app?):
            String(localized: "menu.menuBar.computerUse.agentInApp", defaultValue: "\(agent) in \(app)", table: "ProfileActions", bundle: .localizedModule)
        case let (agent?, nil): agent
        case let (nil, app?): app
        case (nil, nil): text("menu.menuBar.computerUse.anAgent", "An agent")
        }
    }

    static func agentsWorking(_ count: Int) -> String {
        String(localized: "menu.menuBar.agentsWorking", defaultValue: "Agents working: \(count)", table: "ProfileActions", bundle: .localizedModule)
    }

    static func commandsRunning(_ count: Int) -> String {
        String(localized: "menu.menuBar.commandsRunning", defaultValue: "Commands running: \(count)", table: "ProfileActions", bundle: .localizedModule)
    }

    static func needsInput(_ count: Int) -> String {
        String(localized: "menu.menuBar.needsInput", defaultValue: "Needs input: \(count)", table: "ProfileActions", bundle: .localizedModule)
    }

    static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "ProfileActions", bundle: .localizedModule)
>>>>>>> Stashed changes
    }
}
