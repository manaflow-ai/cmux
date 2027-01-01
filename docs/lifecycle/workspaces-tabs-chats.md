# Lifecycle flow: workspaces, tabs and chats (cmux NEXT, Mac)

Part 5 of the lifecycle-flows audit. Leo (2026-11-30 02:12Z): "there's prob a lot more lifecycle flows we need to
audit and just have down pat for everybody".

Workspaces and tabs live in the session daemon (`cmux-tui`, `cmux.protocol/2`); the app's sidebar and tab strip
are views of `workspace.list` and `tab.list`. Chats live in the agent daemon (`acpmux`); the chat list is a view of
`session/list`. Every mutation carries an idempotency key, so a click retried across a reconnect replays instead of
running twice.

## The path

| Flow | Workspace | Tab | Chat |
|------|-----------|-----|------|
| Create | Sidebar `+` → `workspace.create` (`initial_content` terminal or empty); placed on top (the default `NewWorkspacePlacement::Top`; Settings can say bottom or after current) and focused | `⌘T` → `tab.create_terminal` / `tab.create_browser`; added after the others and focused | New chat → `session/new` on the chosen machine |
| Switch | Click a row / `⌃⌘]` → `workspace.focus`; exactly one row is focused | Click / `⌃Tab` → `tab.focus`; one focused tab per pane | Open a chat in the chat pane (app-side; `session/load` attaches its history) |
| Rename | Double-click → `workspace.rename`; blank names refused | Double-click → `tab.rename` | Title bar → `_acpmux/rename` (an agent-made title until the person names it) |
| Close | `workspace.close` (all its tabs); a retry replays, a second close is `selector.not_found` | `⌘W` → `tab.close`; focus moves to the tab left; the last tab's close removes the workspace | Archive → `_acpmux/archive` (unarchive brings it back); delete → `session/delete` |
| Restore after relaunch | Same workspaces, names, order and focus from the session registry | Same tabs, names, order, focus; terminals adopted, not restarted | Same chats, names, archive state and history from the acpmux store |
| Move | Sidebar drag → `workspace.move {index}`; the sidebar document moves with it (#29875) | Strip drag → `tab.move {destination_workspace, destination_screen, destination_pane, index}`, also into another workspace | Local ↔ Cloud ↔ another Mac: `cmux chat move --on local|cloud|auto`, `machine.move` |

Code: `cmux-tui-core/src/resource_router/topology/workspace_mutations.rs` (rename, move),
`cmux-tui-core/src/mux/resource_topology/pane_tab_moves.rs` (`tab.move`), `cmux-tui-core/src/state/sidebar_doc_workspace_move*`,
`acpmux/src/rpc.rs` (`MUX_RENAME`, `MUX_ARCHIVE`), `acpmux/src/auto_session/` (move to the Cloud).

## Journey tests

| Flow | Test | Runs |
|------|------|------|
| Create, close (workspace, tab) | `cmux-tui/tests/create_close_journey.rs` (#69751) | `cargo test -p cmux-tui --test it -- create_close_journey::` |
| Switch, rename, move, then relaunch (workspace, tab) | `cmux-tui/tests/switch_rename_move_journey.rs` | `cargo test -p cmux-tui --test it -- switch_rename_move_journey::` |
| Restore after relaunch and crash (workspace, tab) | `cmux-tui/tests/restore_journey.rs` (#69668) | `cargo test -p cmux-tui --test it -- restore_journey::` |
| Chat rename and archive kept across a SIGKILL | `acpmux/tests/meta_save_kill_point.rs` | `cargo test -p acpmux --test meta_save_kill_point` |
| Chat move between machines | `acpmux/tests/machine_move_journey.rs`, `cmux-tui/tests/cloud_move_journey.rs`, NIGHTLY readback `chat-move-nightly-readback.yml` | fleet |

On cmux-ci: `cmux-ci test -- cargo test -p cmux-tui --test it -- create_close_journey:: switch_rename_move_journey:: restore_journey::`.

## Walk on both profiles

- Fresh profile: `cmux app try` on a fleet Mac with an empty `ACPMUX_HOME` and session state.
- Existing profile: the same with a profile that has several workspaces, split panes, browser and terminal tabs, and
  local and Cloud chats.

For each cell of the path table, record a screenshot, and note anything slow, wrong, unclear or off-style.

| Flow | Object | Fresh | Existing | Bug | PR |
|------|--------|-------|----------|-----|----|
| (walk in progress) | | | | | |

## Known behaviour to keep

- Closing a workspace's last tab removes the workspace (`create_close_journey` logs it).
- A move keeps focus where it was; a refused focus, rename or move changes nothing.
- Focusing a tab (`tab.focus`) focuses its workspace too; `tab.select` picks the tab and leaves focus where it is.
- A moved tab keeps its name and its terminal.
