/// A typed argument value.
public nonisolated enum ActionValue: Sendable, Hashable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case target(ActionTargetRef)

    public var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    public var intValue: Int? {
        if case .int(let value) = self { return value }
        return nil
    }

    public var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    public var targetValue: ActionTargetRef? {
        if case .target(let value) = self { return value }
        return nil
    }
}

/// Who started an action run (plans/cmux-next/OWNERSHIP-PRINCIPLES.md):
/// only a user in this client may change this client's focus, selection
/// or scroll, unless the run asks for it (`focus: true`).
public nonisolated enum ActionOrigin: String, Sendable, Hashable, CaseIterable {
    /// Palette, menu, keyboard, click, drag in this app.
    case user
    case cli
    case mcp
    case script
    /// Another client (a phone, another Mac).
    case remote
    /// A first-party web page in this app (a control the page drew). Never the user's own gesture
    /// by itself: rules that need the user (destructive confirmation, view changes without a
    /// focus request) treat it like automation; only a native confirmation sheet raises a page
    /// call to `user` (PageCallContext.confirmed).
    case page
}

/// Everything a handler needs for one run: the target (right-clicked object,
/// CLI `--target`, or nil for "the focused one") and the collected arguments.
public nonisolated struct ActionInvocation: Sendable, Hashable {
    public var target: ActionTargetRef?
    /// Namespace of a native menu's target. It identifies its owner, never grants authority.
    public var targetMachineID: String?
    public var arguments: [String: ActionValue]
    /// In-app runs are the user's; the control socket sets its caller's.
    public var origin: ActionOrigin
    /// The control socket carried the run (`RegistryControlBridge` sets it on every one). Its
    /// ``origin`` is then only the caller's claim, `user` included, so a handler that gives a
    /// person more than automation (a raw screenshot) checks this, not the origin alone.
    public var viaControlSocket = false
    /// The one-based line of a local chat citation passed to the configured editor.
    public var editorLine: Int?
    /// The calling app preserved by the native provider, even during its user gesture.
    /// Nil for direct native/CLI/page calls; attribution never grants execution authority.
    public var callerApp: String?
    /// The run asked to change this client's view (`action.run` `focus: true`).
    public var focusRequested: Bool
    /// The context of the window whose key-down runs this (the key
    /// dispatcher), checked instead of the registry's process-wide context.
    public var keyContext: ActionContext?
    /// An agent opened this beside its chat (`caller.agent_session` with no
    /// target): the target is the column right of the chat, whose new tab is
    /// selected there while keyboard focus stays in the chat.
    public var besideCaller = false
    /// No column is right of the chat: the target is the chat, and the new
    /// tab moves into a new column right of it.
    public var newColumnBeside = false
    /// A person's click opened this beside the chat (the header's Changes, Preview or Files): its
    /// tab takes the keyboard focus where it lands, and its close gives it back to the chat. An
    /// agent's beside run never takes it. In-app only: the control socket never sets it.
    public var besideTakesFocus = false
    /// `action.run` `background: true`: a tab this run opens stays unselected in
    /// its pane, so the pane keeps showing what the person chose
    /// (plans/cmux-next/agent-browser-passkey-DESIGN.md 3.1).
    public var opensInBackground = false
    /// `caller.agent_session`: the agent chat whose CLI or cmux MCP server sent the run, nil for any
    /// other run. Its claim, like ``origin``: an action an agent may only ask a person for (Move to
    /// Cloud) asks in that chat instead of running.
    public var callerAgentSession: String?
    /// `caller.terminal_id`: the terminal whose cmux CLI sent the run (an agent running in a
    /// terminal), nil for any other run. Like ``callerAgentSession``, the caller's own claim.
    public var callerTerminal: String?
    /// `caller.home_chat`: a Chief turn sent the run (the Chief host sets it); its chat is Home's.
    /// Like ``callerAgentSession``, the caller's own claim: it names who asks, it grants nothing.
    public var callerHomeChat = false
    /// A split that opens a terminal even where a person's split opens the New Tab page (the chat
    /// header's Terminal, cx-00n1). In-app only: the control socket never sets it.
    public var opensTerminal = false
    /// An action's key binding ran this (``RegistryKeyBindings/run(_:keyContext:target:)`` or a
    /// Ghostty keybind): a key press on its shortcut, not a click, a menu item or a palette row.
    /// In-app only: the control socket never sets it.
    public var byShortcut = false
    /// A run whose terminal must stay in the current workspace/pane (`newTab.*` actions and
    /// `remote.openTerminalHere`) rather than redirecting via `newTerminal.opensWorkspace`.
    /// In-app only: the control socket never sets it.
    public var staysInWorkspace = false
    /// A run the sidebar sends for one of its rows (a row's close button or speaker, a middle-click,
    /// Delete on the selection): each row by itself, never widened to the selection. In-app only.
    public var closesRowOnly = false
    /// A person's unconfirmed Close Workspace: the destructive gate let it run at the press, and the
    /// handler asks about running programs itself, with the row still in place (`WorkspaceCloseFlow`).
    /// In-app only: the control socket never sets it.
    public var asksIfRunning = false
    /// The timestamp (`NSEvent.timestamp`, seconds of system uptime) of the key press or click
    /// that started this run, when the run went through a gate first (a confirmation sheet, the
    /// palette asking for an argument) and so may run in a later turn, outside that event's
    /// dispatch. The registry stamps it when the gate starts; the run's `action.*` signposts
    /// report its age when no input event is being dispatched at the run. Nil for every other run.
    public var inputTimestamp: Double?
    /// The person chose this run from an open menu (the main menu or a context menu, `ActionMenuTarget`), not with a key
    /// equivalent: AppKit runs a chosen item's action after the menu's tracking, outside any input event's dispatch, so no
    /// event names the person; the run's focus choices count as theirs (`FocusState.personMoveSeq`). In-app only.
    public var menuPick = false
    /// The right-click menu the person picked this run from (`ActionMenuPayload.menu`), nil for any other run. One
    /// action placed in several menus tells them apart by it (Point at Element: a native tab's menu or the chat page's,
    /// whose targets are both the tab). In-app only: the control socket never sets it.
    public var menuContext: ActionMenuContext?

    public init(target: ActionTargetRef? = nil, arguments: [String: ActionValue] = [:], origin: ActionOrigin = .user,
                focusRequested: Bool = false, keyContext: ActionContext? = nil) {
        self.target = target
        self.arguments = arguments
        self.origin = origin
        self.focusRequested = focusRequested
        self.keyContext = keyContext
    }

    /// This run scoped to the machine that owns its target (nil: unscoped). A forked or SSH machine
    /// keeps this Mac's tab ids, so the id alone can name two tabs.
    public func onMachine(_ machineID: String?) -> ActionInvocation {
        var scoped = self
        scoped.targetMachineID = machineID
        return scoped
    }

    /// Whether the run may change this client's focus, selection, shown
    /// workspace or key window.
    public var allowsViewChange: Bool {
        origin == .user || focusRequested || arguments["focus"]?.boolValue == true
    }

    /// A person asked for this run (a click, the palette, a key, a `cmux` command): only such a
    /// run may take over a remote session another daemon holds (HQ #4877 G5).
    public var isPersonsRequest: Bool { origin == .user || origin == .cli }

    /// A run the CLI, MCP or a script started: a browser tab it opens is an agent's, where no saved password fills in
    /// (plans/cmux-next/browser.md). Whether it opens behind: Rust's (cmux-window-rules `tabs::browser_placement`);
    /// never over the person's page (agent-browser-passkey-DESIGN.md 3.1).
    public var isScripted: Bool { [.cli, .mcp, .script].contains(origin) }

    /// The tab an agent's new tab opens right after: the tab such a run names (`browser right`'s and `new-tab`'s name
    /// the agent's own tab), unless it opens beside its caller. Never the strip's end. Leo 2026-11-30: "you should be
    /// able to open up a tab not at the rightmost part of the pane but immediately to the right of your own tab".
    public var agentTabAnchorID: String? {
        guard isScripted, !besideCaller, let target, target.kind == .tab else { return nil }
        return target.id
    }

    public subscript(_ name: String) -> ActionValue? {
        arguments[name]
    }

    /// A non-empty file path or data source argument `name` (an import or export file, a browser
    /// to read) as the caller named it, or nil when none is named or a page asks: page script
    /// never names a file or a source, the person picks it in the action's own panel.
    public func callerNamedSource(_ name: String) -> String? {
        guard origin != .page, let text = arguments[name]?.stringValue, !text.isEmpty else { return nil }
        return text
    }

    /// Whether a destructive action was confirmed (`confirm: true`).
    public var isConfirmed: Bool { arguments[ActionArgument.confirmName]?.boolValue == true }

    /// The sidebar's own close of workspace row `id` (`closesRowOnly`).
    public init(closingRow id: String) {
        self.init(target: ActionTargetRef(kind: .workspace, id: id))
        closesRowOnly = true
    }

    /// This invocation with `confirm: true`.
    public func confirmed() -> ActionInvocation {
        var copy = self
        copy.arguments[ActionArgument.confirmName] = .bool(true)
        return copy
    }

    /// This invocation marked as triggered by a keyboard shortcut (`byShortcut = true`).
    public func fromShortcut() -> ActionInvocation {
        var copy = self
        copy.byShortcut = true
        return copy
    }

    /// This invocation marked to stay in the current workspace/pane (`staysInWorkspace = true`).
    public func stayingInWorkspace() -> ActionInvocation {
        var copy = self
        copy.staysInWorkspace = true
        return copy
    }

    /// The first argument's text form, for handlers that take one string.
    var legacyArgument: String? {
        let values = arguments.filter { $0.key != ActionArgument.confirmName }
        guard let value = values.values.first, values.count == 1 else { return nil }
        switch value {
        case .string(let text): return text
        case .int(let number): return String(number)
        case .bool(let flag): return String(flag)
        case .target(let ref): return ref.id
        }
    }
}

public extension ActionInvocation {
    /// Whether this is a person's own run in this app (palette, menu, keyboard, click): the only run
    /// that gets what automation must not (raw screen pixels, a read of a folder macOS guards). A run
    /// the control socket carries is automation even when it claims the `user` origin, and so is a
    /// run that names a caller (an app, an agent chat or a terminal), even during the person's gesture in it.
    nonisolated var isPersonsOwnRun: Bool {
        origin == .user && !viaControlSocket && callerApp == nil && callerAgentSession == nil && callerTerminal == nil
    }
}
