// cmux NEXT action catalog data. Edit by hand: this is the source of truth.
//! The `TerminalActionCatalog` actions.

use super::args;
use crate::model::*;
use crate::text::t;

const GROUP: &str = "TerminalActionCatalog";

/// A terminal of the session, by its `term_…` id; the palette lists them from the daemon's
/// `terminal.list` (`op:terminal.list`), by title.
#[rustfmt::skip]
const PROJECT_TERMINAL: Argument = Argument { name: "terminal", title: t("LayoutActions", "argument.terminal.project", "Terminal"), kind: ArgKind::String, required: true, suggestions: Some(Suggestions { source: "op:terminal.list", pinned: &[], other_title: None, allows_multiple: false }), is_target_name: false, is_target_description: false, is_supplied_by_target: false, asked_in_palette: false };

#[rustfmt::skip]
pub static ACTIONS: &[Action] = &[
    Action {
        id: "toggleTerminalCopyMode",
        group: GROUP,
        title: t("ActionCatalog", "action.toggleTerminalCopyMode", "Toggle Copy Mode"),
        keywords: &["vi", "select", "scrollback"],
        default_shortcut: Some(Shortcut { key: "m", modifiers: SHIFT | CMD }),
        category: "terminal",
        symbol: "character.cursor.ibeam",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal toggle-copy-mode",
        ..Action::DEFAULT
    },
    Action {
        id: "focusTextBoxInput",
        group: GROUP,
        title: t("ActionCatalog", "action.focusTextBoxInput", "Focus TextBox"),
        keywords: &["input", "compose"],
        default_shortcut: Some(Shortcut { key: "a", modifiers: OPT | CMD }),
        category: "terminal",
        symbol: "text.cursor",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("focusMove")), context_menu_exemption: Some("focusMove"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal focus-textbox",
        focuses: true,
        ..Action::DEFAULT
    },
    Action {
        id: "palette.terminalToggleTextBoxInput",
        group: GROUP,
        title: t("ActionCatalog", "action.palette.terminalToggleTextBoxInput", "Toggle TextBox"),
        keywords: &["input", "compose"],
        category: "terminal",
        symbol: "rectangle.and.pencil.and.ellipsis",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal toggle-textbox",
        ..Action::DEFAULT
    },
    Action {
        id: "cycleTextBoxSubmitAction",
        group: GROUP,
        title: t("ActionCatalog", "action.cycleTextBoxSubmitAction", "Cycle TextBox Submit Action"),
        keywords: &["input", "compose"],
        default_shortcut: Some(Shortcut { key: "\t", modifiers: SHIFT }),
        category: "terminal",
        symbol: "arrow.triangle.swap",
        surfaces: KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        requires: &["textBoxFocused"],
        targets: &["pane"],
        cli_name: "terminal cycle-textbox-submit-action",
        ..Action::DEFAULT
    },
    Action {
        id: "attachTextBoxFile",
        group: GROUP,
        title: t("ActionCatalog", "action.attachTextBoxFile", "Attach File to TextBox"),
        keywords: &["input", "attachment"],
        default_shortcut: Some(Shortcut { key: "a", modifiers: OPT | SHIFT | CMD }),
        category: "terminal",
        symbol: "paperclip",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal attach-file-to-textbox",
        ..Action::DEFAULT
    },
    Action {
        id: "sendCtrlFToTerminal",
        group: GROUP,
        title: t("ActionCatalog", "action.sendCtrlFToTerminal", "Send Ctrl-F to Terminal"),
        keywords: &["control", "key"],
        category: "terminal",
        symbol: "keyboard.badge.ellipsis",
        surfaces: PALETTE | KEYBOARD | MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal send-ctrl-f-to",
        main_menu: Some("edit"),
        ..Action::DEFAULT
    },
    Action {
        id: "pasteLastScreenshot",
        group: GROUP,
        title: t("ActionCatalog", "action.pasteLastScreenshot", "Paste Last Screenshot"),
        keywords: &["image", "paste"],
        category: "terminal",
        symbol: "photo.on.rectangle",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal paste-last-screenshot",
        ..Action::DEFAULT
    },
    // Insert Path: a file panel, then the chosen files' and folders' paths, shell-quoted and
    // space-separated, pasted into the terminal's input, as a drop of those files does. A `path`
    // argument (action.run, MCP) inserts that path without the panel. Ctrl-Cmd-I in a terminal
    // only: the browser's View Site Information keeps it there.
    Action {
        id: "insertPath",
        group: GROUP,
        title: t("ActionCatalog", "action.insertPath", "Insert Path…"),
        keywords: &["file", "folder", "path", "choose", "browse", "paste"],
        default_shortcut: Some(Shortcut { key: "i", modifiers: CTRL | CMD }),
        category: "terminal",
        symbol: "text.insert",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        arguments: &[args::PATH.optional()],
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal insert-path",
        ..Action::DEFAULT
    },
    // Connected Devices: the tab's terminal's shared grid and why, every device showing it with the
    // size it asks for, and this Mac's Terminal Size When Shared (`mobile.terminalSizing`,
    // `mobile.terminalSizingOrder`), in one popover. The iPhone's terminal title menu has the same
    // row, and the Mac pane's size chip (top-trailing, while another device sizes the terminal)
    // opens the same popover. Aziz, 2026-12-04: "Similar configuration should be accessible via
    // the context menu of the tab on Mac."
    Action {
        id: "terminal.connectedDevices",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.connectedDevices", "Connected Devices…"),
        keywords: &["iphone", "phone", "ipad", "device", "devices", "connected", "shared", "size", "sizing", "resize", "dimensions", "columns", "rows", "grid", "take over"],
        category: "terminal",
        symbol: "iphone",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("guiOnly")), context_menus: &[Placement::at("tab", "identity", 592)], ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "action terminal-connected-devices",
        ..Action::DEFAULT
    },
    Action {
        id: "terminal.keep",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.keep", "Keep Terminal Running After Close"),
        keywords: &["keep", "detach", "background", "reap"],
        category: "terminal",
        symbol: "pin",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("pointerMenuTrim"), ..SurfacePlan::DEFAULT },
        arguments: &[args::ON.optional()],
        targets: &["tab"],
        cli_name: "terminal keep",
        ..Action::DEFAULT
    },
    // Show Last Line in Sidebar: the tab's terminal's last output line under its workspace in the
    // sidebar (`terminal-tail-pin-v1`), as `cmux terminal <term> pin-tail on|off`; off clears it.
    // In the workspace category, where the line shows: a row in a terminal category needs its App
    // handler before it lands (HandlerCoverage), and this one's follows the re-pin.
    Action {
        id: "terminal.pinTail",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.pinTail", "Show Last Line in Sidebar"),
        keywords: &["pin", "tail", "last line", "output", "status", "sidebar"],
        category: "workspace",
        symbol: "sidebar.left",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("pointerMenuTrim"), ..SurfacePlan::DEFAULT },
        arguments: &[args::ON.optional()],
        targets: &["tab"],
        cli_name: "terminal pin-tail",
        ..Action::DEFAULT
    },
    // Show Terminal in New Tab: a new tab in the pane showing a live terminal (one kept running
    // after its tab closed, or another tab's), as `cmux terminal <term> project` (the daemon's
    // verb, terminal.project). In the workspace category: the row adds a tab, and a row in a
    // terminal category needs its App handler before it lands (HandlerCoverage).
    Action {
        id: "terminal.project",
        group: GROUP,
        title: t("LayoutActions", "action.terminal.project", "Show Terminal in New Tab…"),
        keywords: &["terminal", "project", "show", "reattach", "attach", "restore", "kept", "detached", "background", "mirror", "tab"],
        category: "workspace",
        symbol: "rectangle.portrait.on.rectangle.portrait",
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("ownerVerb")), context_menu_exemption: Some("noObject"), ..SurfacePlan::DEFAULT },
        arguments: &[PROJECT_TERMINAL],
        targets: &["pane"],
        cli_name: "action terminal-project",
        ..Action::DEFAULT
    },
    Action {
        id: "clearScreenKeepScrollback",
        group: GROUP,
        title: t("ActionCatalog", "action.clearScreenKeepScrollback", "Clear Screen (Keep Scrollback)"),
        keywords: &["clear", "reset"],
        default_shortcut: Some(Shortcut { key: "k", modifiers: SHIFT | CMD }),
        category: "terminal",
        symbol: "eraser",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("pointerMenuTrim"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal clear-screen-keep-scrollback",
        ..Action::DEFAULT
    },
    Action {
        id: "find",
        group: GROUP,
        title: t("ActionCatalog", "action.find", "Find…"),
        keywords: &["search"],
        default_shortcut: Some(Shortcut { key: "f", modifiers: CMD }),
        category: "terminal",
        symbol: "magnifyingglass",
        surfaces: PALETTE | KEYBOARD | MENU | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menus: &[Placement::at("agentChat", "layout", 100).label(t("AgentChatMenu", "menu.agentChat.findInChat", "Find in Chat…"))], ..SurfacePlan::DEFAULT },
        arguments: &[args::TEXT.optional()],
        targets: &["pane"],
        cli_name: "terminal find",
        main_menu: Some("edit"),
        ..Action::DEFAULT
    },
    Action {
        id: "findInDirectory",
        group: GROUP,
        title: t("ActionCatalog", "action.findInDirectory", "Find in Directory…"),
        keywords: &["search", "grep"],
        default_shortcut: Some(Shortcut { key: "f", modifiers: SHIFT | CMD }),
        category: "terminal",
        symbol: "doc.text.magnifyingglass",
        surfaces: PALETTE | KEYBOARD | MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        arguments: &[args::TEXT],
        targets: &["pane"],
        cli_name: "terminal find-in-directory",
        main_menu: Some("edit"),
        ..Action::DEFAULT
    },
    // Go to Directory: the focused terminal's shell changes to a typed directory (`cd`), as
    // Finder's Go to Folder (Shift-Cmd-G). Shift-Cmd-G's other owners (Group Selected Workspaces,
    // the browser's Find Previous) keep it outside a focused terminal.
    Action {
        id: "terminal.goToDirectory",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.goToDirectory", "Go to Directory…"),
        keywords: &["cd", "folder", "path", "change directory", "jump"],
        default_shortcut: Some(Shortcut { key: "g", modifiers: SHIFT | CMD }),
        category: "terminal",
        symbol: "arrow.right.circle",
        surfaces: PALETTE | KEYBOARD,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        arguments: &[args::PATH],
        requires: &["terminalFocused"],
        targets: &["tab"],
        cli_name: "terminal go-to-directory",
        ..Action::DEFAULT
    },
    Action {
        id: "findNext",
        group: GROUP,
        title: t("ActionCatalog", "action.findNext", "Find Next"),
        keywords: &["search"],
        default_shortcut: Some(Shortcut { key: "g", modifiers: CMD }),
        category: "terminal",
        symbol: "chevron.down.circle",
        surfaces: PALETTE | KEYBOARD | MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        targets: &["pane"],
        cli_name: "terminal find-next",
        main_menu: Some("edit"),
        ..Action::DEFAULT
    },
    Action {
        id: "findPrevious",
        group: GROUP,
        title: t("ActionCatalog", "action.findPrevious", "Find Previous"),
        keywords: &["search"],
        default_shortcut: Some(Shortcut { key: "g", modifiers: OPT | CMD }),
        category: "terminal",
        symbol: "chevron.up.circle",
        surfaces: PALETTE | KEYBOARD | MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        targets: &["pane"],
        cli_name: "terminal find-previous",
        main_menu: Some("edit"),
        ..Action::DEFAULT
    },
    Action {
        id: "hideFind",
        group: GROUP,
        title: t("ActionCatalog", "action.hideFind", "Hide Find Bar"),
        keywords: &["search", "close"],
        default_shortcut: Some(Shortcut { key: "f", modifiers: OPT | SHIFT | CMD }),
        category: "terminal",
        symbol: "xmark.circle",
        surfaces: PALETTE | KEYBOARD | MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("liveInput"), ..SurfacePlan::DEFAULT },
        targets: &["pane"],
        cli_name: "terminal hide-find-bar",
        main_menu: Some("edit"),
        ..Action::DEFAULT
    },
    Action {
        id: "useSelectionForFind",
        group: GROUP,
        title: t("ActionCatalog", "action.useSelectionForFind", "Use Selection for Find"),
        keywords: &["search", "selection"],
        default_shortcut: Some(Shortcut { key: "e", modifiers: CMD }),
        category: "terminal",
        symbol: "text.magnifyingglass",
        surfaces: PALETTE | KEYBOARD | MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menu_exemption: Some("pointerMenuTrim"), ..SurfacePlan::DEFAULT },
        targets: &["pane"],
        cli_name: "terminal use-selection-for-find",
        main_menu: Some("edit"),
        ..Action::DEFAULT
    },
    Action {
        id: "terminalCopy",
        group: GROUP,
        title: t("ActionCatalog", "action.terminalCopy", "Copy"),
        keywords: &["clipboard"],
        default_shortcut: Some(Shortcut { key: "c", modifiers: CMD }),
        category: "terminal",
        symbol: "doc.on.doc",
        surfaces: CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menus: &[Placement::at("terminalSelection", "edit", 0)], ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal copy",
        ..Action::DEFAULT
    },
    Action {
        id: "terminalPaste",
        group: GROUP,
        title: t("ActionCatalog", "action.terminalPaste", "Paste"),
        keywords: &["clipboard"],
        default_shortcut: Some(Shortcut { key: "v", modifiers: CMD }),
        category: "terminal",
        symbol: "doc.on.clipboard",
        surfaces: CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menus: &[Placement::at("terminalSelection", "edit", 1)], ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal paste",
        ..Action::DEFAULT
    },
    Action {
        id: "resetTerminal",
        group: GROUP,
        title: t("ActionCatalog", "action.resetTerminal", "Reset Terminal"),
        keywords: &["clear", "reset"],
        category: "terminal",
        symbol: "arrow.counterclockwise",
        surfaces: CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("pointerMenuTrim"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal reset",
        ..Action::DEFAULT
    },
    Action {
        id: "reconnectPane",
        group: GROUP,
        title: t("ActionCatalog", "action.reconnectPane", "Reconnect Pane"),
        keywords: &["reconnect", "daemon"],
        category: "terminal",
        symbol: "arrow.triangle.2.circlepath.circle",
        surfaces: CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menus: &[Placement::at("pane", "connection", 201).folder("connection")], ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal reconnect-pane",
        ..Action::DEFAULT
    },
    Action {
        id: "resumeCommandSet",
        group: GROUP,
        title: t("ActionCatalog", "action.resumeCommandSet", "Set Resume Command…"),
        keywords: &["resume", "fork"],
        category: "terminal",
        symbol: "play.circle",
        surfaces: CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noTargetSurface"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        arguments: &[args::COMMAND],
        targets: &["pane"],
        cli_name: "terminal set-resume-command",
        ..Action::DEFAULT
    },
    Action {
        id: "resumeCommandEdit",
        group: GROUP,
        title: t("ActionCatalog", "action.resumeCommandEdit", "Edit Resume Command…"),
        keywords: &["resume", "fork"],
        category: "terminal",
        symbol: "play.square",
        surfaces: CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("familyMember")), context_menu_exemption: Some("noTargetSurface"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        arguments: &[args::COMMAND],
        targets: &["pane"],
        cli_name: "terminal edit-resume-command",
        ..Action::DEFAULT
    },
    Action {
        id: "resumeCommandClear",
        group: GROUP,
        title: t("ActionCatalog", "action.resumeCommandClear", "Clear Resume Command"),
        keywords: &["resume", "fork"],
        category: "terminal",
        symbol: "stop.circle",
        surfaces: CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("noTargetSurface"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal clear-resume-command",
        ..Action::DEFAULT
    },
    Action {
        id: "terminal.runLastCommandAgain",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.runLastCommandAgain", "Run Last Command Again"),
        keywords: &["repeat", "rerun", "history", "again"],
        category: "terminal",
        symbol: "arrow.clockwise.circle",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("pointerMenuTrim"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["pane"],
        cli_name: "terminal run-last-command-again",
        ..Action::DEFAULT
    },
    Action {
        id: "terminal.fixLastCommand",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.fixLastCommand", "Fix Last Command with Agent"),
        keywords: &["fix", "error", "failed", "agent", "chat", "exit", "debug", "ask"],
        category: "terminal",
        symbol: "wrench.and.screwdriver",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menus: &[Placement::at("terminalSelection", "edit", 9)], ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["tab"],
        cli_name: "terminal fix-last-command",
        ..Action::DEFAULT
    },
    Action {
        id: "terminal.sendLastOutputToChat",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.sendLastOutputToChat", "Send Last Output to Chat"),
        keywords: &["output", "command", "agent", "chat", "send", "ask", "result"],
        category: "terminal",
        symbol: "text.bubble",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("pointerMenuTrim"), ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["tab"],
        cli_name: "terminal send-last-output-to-chat",
        ..Action::DEFAULT
    },
    Action {
        id: "terminal.sendSelectionToChat",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.sendSelectionToChat", "Send Selection to Chat"),
        keywords: &["selection", "agent", "chat", "send", "ask", "quote"],
        category: "terminal",
        symbol: "bubble.left.and.text.bubble.right",
        surfaces: PALETTE | CONTEXT_MENU,
        surface_plan: SurfacePlan { cli: Some(Decision::Exempt("liveInput")), context_menus: &[Placement::at("terminalSelection", "edit", 7)], ..SurfacePlan::DEFAULT },
        requires: &["terminalFocused"],
        targets: &["tab"],
        cli_name: "terminal send-selection-to-chat",
        ..Action::DEFAULT
    },
    // Open Port in Browser: the port the tab's terminal printed and still listens on (the tab's
    // port mark) in a browser tab of the terminal's own computer, as a click on the mark does.
    // In the browser category: the row lands before its App handler (step A of an app FFI change),
    // and a row in a terminal category needs that handler before the re-pin (HandlerCoverage).
    Action {
        id: "terminal.openPort",
        group: GROUP,
        title: t("ActionCatalog", "action.terminal.openPort", "Open Port in Browser"),
        description: Some("Opens the port that the tab's terminal printed and that still listens (the tab's port mark) in a browser tab bound to the terminal's computer. Fails when the terminal shows no port."),
        keywords: &["port", "localhost", "server", "dev server", "listen", "url", "browser", "open", "preview", "web"],
        category: "browser",
        symbol: "safari",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menu_exemption: Some("pointerMenuTrim"), ..SurfacePlan::DEFAULT },
        targets: &["tab"],
        cli_name: "terminal open-port",
        ..Action::DEFAULT
    },
    Action {
        id: "palette.terminalOpenDirectory",
        group: GROUP,
        title: t("ActionCatalog", "action.palette.terminalOpenDirectory", "Open Current Directory In…"),
        keywords: &["finder", "editor", "open in"],
        category: "terminal",
        symbol: "arrow.up.forward.app",
        surface_plan: SurfacePlan { cli: Some(Decision::Offered), context_menus: &[Placement::at("terminalSelection", "inspect", 0)], ..SurfacePlan::DEFAULT },
        // `app`: an editor id (listed, the default first), `finder`, `terminal`, or any app by name, bundle id or path.
        arguments: &[args::EDITOR],
        targets: &["pane"],
        cli_name: "terminal open-current-directory-in",
        ..Action::DEFAULT
    },
];
