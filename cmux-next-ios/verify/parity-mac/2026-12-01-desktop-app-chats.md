# Desktop app chats listed (Claude and Codex desktop sessions as rows, on by default)

- Section: Chats
- Mac sends: none new. The Mac's acpmux daemon lists each live Claude desktop session and Codex desktop thread as a watched chat (`agents.desktopSessions.enabled`, on by default; `cmux-tui/crates/acpmux/src/hub/desktop_bridge.rs`), so they are rows of the same session list (`acpmux ls`, the sidebar, the MCP tools)
- Phone: the paired Mac's chat list, which carries these rows as it carries any watched chat; the phone reads no desktop app itself and has none of its own
- State: partial
- Notes: Leo 2026-12-01 ("acpmux/cmux should be able to see the desktop sessoins"). A phone sees these rows only through the Mac it is linked to. A Codex row takes a message; a Claude row is view only until its session registers a name, and the phone gets the Mac's read-only refusal for it. The setting is changed on the Mac (Settings, palette, `cmux settings`). Not yet opened on a phone or the simulator: the rows reach it by the existing list path, with no phone code changed.
