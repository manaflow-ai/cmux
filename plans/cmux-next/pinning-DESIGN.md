# Pinning everywhere (2026-10-20)

Ask (Lawrence): "make sure pinning workspaces, pinning groups, pinning tabs, everything about pinning
that can be pinned, like pinning workspaces in groups, works, and is accessible from right click/cmd
shift p/mcp etc".

Builds on a219's pinned groups (`sidebar-ordering-DESIGN.md`, landed 8414192fcf8..304de7d49e4): a
pinned group is in the Pinned band, shows its pin, and its menu reads Unpin Group.

## Rules

1. **One action per pinnable object.** The right-click menu, Cmd-Shift-P, the `cmux` CLI and MCP run
   the same catalog action (`PinningSurfacesTests`). Its title reads Pin … or Unpin … for the target.
2. **Pinned first, in the person's order.** A pin goes last among the pins of its container (the
   Pinned band, or its group). Pins keep their order until the person moves them. A sorted group
   (Name, Recent) sorts its pinned members first, then the rest. A member pinned in its group never
   draws behind a fold (Done, Settled, Automatic) or behind "Show N more"; archiving it unpins it.
3. **A workspace that is a member of a group is pinned inside its group** (2026-12-07). Pin leaves it
   a member, marks it (`extra.pinned`) and puts it last among the group's pinned members, which the
   group lists first; its row draws the pin mark, its menu reads Unpin Workspace and
   `workspace list --pinned` lists it with its group. This holds in a machine section, in a pinned
   group and in a nested group. Every other item (a loose row, a group, a link, tab or app in a
   group) pins to the end of the Pinned band; a link, tab or app that Pin takes there stores the
   space of the window that pinned it, out of a group as from a list's top level
   (`SidebarDocStore.pin`). This replaces the rule of 2026-11-23 (ask-b5d3e0efb6),
   under which Pin took a member out of its group to the Pinned band; a row that rule moved is a
   band row and stays one. No stored format changed: the mark is the one the document has carried
   since the first version of this design, and the daemon no longer clears it when it opens.
4. **A move keeps a row's pin, and each run keeps to its side.** A move cannot put an unpinned
   member above a pinned one, or a pinned member below an unpinned one: the place asked for is
   brought to the nearest place on the row's own side. A pinned member moved into another group is
   pinned there. A workspace moved from the top level of the Pinned band into a group is a pinned
   member of it, and a pinned member moved to the band's top level is a band row; with no place
   named, each goes last among the pins. A row moved to the top level of a list is not pinned there
   (a drag there is refused by the drop rules; a move asked by a command is taken as asked). A group
   moved into a group has no pin of its own there, and its members keep theirs. A new workspace
   placed in a pinned group is an unpinned member.
5. **Unpin goes to a sensible place.**
   - A member pinned in its group: it stays a member, right under the group's other pinned
     members (the top of the unpinned members).
   - A workspace in the Pinned band: to the top of its own machine section (preserving selection
     order for a batch), rather than returning to its original position and shifting the sidebar
     down.
   - A group in the Pinned band: back where it was pinned from (into its parent group when it
     came from one, first there when it was first), after the
     neighbor it sat after, while that neighbor still sits there and the destination still accepts
     the item. The same placement rules validate moves and remembered destinations: a changed
     machine, descendant cycle, or excessive group depth falls back to the top of its machine
     section (Chief's default, 2026-10-20: as Move to Top). The old rule was the end of the section.
6. **Groups, and a group that goes (a283, remote groups slice 1).** A top-level group pins and unpins
   with its whole tree, and each member keeps its own pin through Pin Group and Unpin Group. A
   nested group pins to the Pinned band (with its subtree) and unpins back into its own parent; a
   workspace in a nested group is pinned inside that group (rule 3). A member of a pinned tree is
   not pinned by that: Pin pins it inside its group, and Unpin on an unpinned member leaves it.
   Ungroup keeps a pinned member pinned: in the parent group when there is one, as a band row when
   the group sat in the Pinned band, and at the end of the Pinned band when the group sat at the
   top level of a list (its other members stay where the group was). Closing a pinned member, alone
   or with its group, is closing a member: its row goes in a machine section and stays (closed,
   still pinned) in a pinned group.
   Pinned keeps closed workspaces and the groups that hold them. When Unpin moves
   a tree back into its machine section, the daemon closes the workspaces that are not open, and the
   groups that this empties go, as when the last workspace closes there.
7. **Pins survive restart.** Sidebar pins are rows of the daemon's sidebar document (`extra.pinned`,
   `extra.unpin_to` on the item). Tab, screen and tab-group pins are daemon state. Home conversation
   pins are stored with the conversation's owner, or for this account on this Mac. Extension pins
   are Chromium profile state.
8. **Undo.** A user's pin is one undo step (Edit > Undo). The document's inverse is the item's old
   row, so undo restores the pin mark and the order together.

The reducer (`cmux-layout-reducer/src/sidebar_doc/reduce.rs`: `pin`, `unpin`, `place`) is the only
judge. The app's mirror runs the same reducer, so the row the app draws at once is the row the daemon
stores. Tests: `sidebar_doc::pin_in_group_tests` and `sidebar_doc::pin_tests` (Rust; the daemon's
`state::workspace_pin_tests` for the CLI's reads and for a relaunch), `SidebarDocPinInGroupTests` (the client
reads the mark).

### Not pinnable

- **Panes.** A pane has no pin. Dock Column (`column.dock*`) keeps a column on one side; it is the
  nearest equivalent.
- **Sidebar link, tab and app rows.** "Add to Top" (`workspace.toggleTop`) and the Pinned band hold
  them; they have no separate pin toggle.
- **Rooms and git checkpoints** pin only through the daemon's own MCP tools (`room_pin`,
  `git_checkpoint_pin`); they have no app surface and were not checked here.

## Matrix

Surfaces: right-click menu, Cmd-Shift-P, `cmux` CLI, MCP, a keyboard shortcut (bindable in Settings
and cmux.json; "default" names a preset key), drag. The state comes from the code, the catalog and the
tests. Nothing in this matrix was tried in the running app.

| Item | Right-click | Cmd-Shift-P | CLI | MCP | Shortcut | Drag | Before | After |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Workspace, top level (`palette.toggleWorkspacePin`) | works | works | `workspace pin-unpin` works | `app_workspace_pin_unpin` works | **missing** (not bindable) → bindable, no default | drop on Pinned works | Unpin sent it to the end of its section | Unpin puts it back where it was, else first |
| Workspace in a group (same action) | **broken**: Pin took it out of the group | **broken** | **broken** | **broken** | as above | in-group order not kept | pinned meant "leave the group" | stays in its group, first; Unpin keeps it in the group; menu reads Unpin |
| Workspace in a pinned group | **broken**: Pin took it out of the group, to the band's top level | **broken** | **broken** | **broken** | as above | n/a | pinning left the group | pins inside that group; reads Pin until then |
| Workspace group (`workspaceGroup.togglePin`) | works (a219) | **missing** before a219 → works (a219, 8414192fcf8) | `workspace-group toggle-pin` works | `app_workspace_group_toggle_pin` works | not bindable (unchanged) | drop on Pinned works | Unpin sent it to the end | back where it was, else first |
| Workspace group, daemon without the sidebar document | works (keeps the group) | works (a219) | works | works | not bindable | n/a | **broken**: did not list first | lists first in its section |
| Workspace in another session (the Chief's `cmux-chief-*` session, SSH, Cloud) | **broken**: the document pinned it, its daemon's `pinned` flag stayed false (a316) | **broken** | **broken** | **broken** | as above | **broken** | the TUI, iOS and `workspace list` did not show it pinned | its own daemon's flag follows each pin and unpin |
| Workspace the document does not place yet | Pin works (adopt then pin) | works | works | works | n/a | works | **broken**: Move to Top could not lift it when its machine had no section here | adopt makes the section, then it moves |
| Pane tab, terminal or agent (`palette.toggleTabPin`) | works | works | `tab pin-unpin` works | `app_tab_pin_unpin`, `tab_pin`, `tab_unpin` work | default Opt-Cmd-P | stays in the pinned run | works | unchanged |
| Browser tab (same action, plus `browser.resetPinnedTab`) | works, plus Back to Pinned Page | works | `tab pin-unpin`, `browser back-to-pinned-page` work | works | default Opt-Cmd-P | stays in the pinned run | works | unchanged |
| Tab group in a pane (`tabGroup.save` / `tabGroup.unsave`, Chrome's pin = save) | works (one of the two rows) | works | `tab-group save` / `unsave` work | `app_tab_group_save` / `unsave` work | not bindable (unchanged) | n/a | works | unchanged |
| Screen (`screen.togglePin`) | works | works | `screen toggle-pin` works | `app_screen_toggle_pin` works | not bindable (unchanged) | n/a | works | unchanged |
| Browser extension (`browser.extension.pin` / `unpin`, `move`) | Extensions menu pin works | works | `extension pin` / `unpin` / `move` work | `app_extension_pin` / `unpin` / `move` work | bindable, no default | reorder pinned works | works | unchanged |
| Home conversation: Chief, DM, group (`home.togglePin`, new) | Pin row works | **missing** → works | **missing** → `home pin-unpin [--conversation ID] [--pinned true\|false]` | **missing** → `app_home_pin_unpin` | **missing** → bindable, no default | drag into the grid works | right-click and drag only | one action; the row's Pin and a tile dragged out run it |

## Open after this change

- A member pinned in its group draws a small filled pin in its row's trailing cluster at rest, beside its own
  icon and status (https://github.com/manaflow-ai/cmux/issues/56146: without it the row read as unpinned).
- The TUI and iOS read the legacy `pinned` flag. The app now sets it on the workspace's own daemon with
  every pin (`WorkspacePinFlags`), so they show a pin made in the app; they do not know a pin inside a
  group from one in the Pinned band. A legacy pin of a grouped workspace now pins inside the group.
- The iPhone app lists a member pinned in its group in its group, in the document's order (pinned members
  first), and leads its name with the pin, as the Mac's row does; Pin on a member from the phone pins it inside
  its group (cmux-next-ios/verify/parity-mac/2026-12-18-workspaces-archive-and-pin-in-group.md).
- The terminal UI's pin key and menu read the document: a row of Pinned and a member pinned in its group read
  pinned (Unpin), a plain member of a pinned group reads unpinned (Pin). Its rail lists pinned members first and
  draws no pin mark.
- Cmd-1 to Cmd-9 follow the order the sidebar lists, so a pin inside a group moves the numbers of that
  group's rows only.
- Group by Status dissolves groups: a pin inside a group has no place to show there, and the rows list
  under their states in the document's order.
- Group, tab-group and screen pins cannot take a shortcut yet. They were left unchanged to keep this
  change small.
- Pin/Unpin Workspace reads the confirmed document. Between a click and the daemon's echo (one round
  trip), the menu title can still read the old state.
