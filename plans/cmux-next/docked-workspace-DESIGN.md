# cmux next: docked workspaces (the window frame)

Status: on by default since 2026-11-05 (the Chief window dock, below); Debug Settings `window.dockedWorkspaces`
turns it off.
User request (Lawrence, verbatim): "build some prototypes of docked columns/rows that are docked
to window, not workspace … needs to have same tabbing/pane/column/row system, so it is in a
sense, a workspace itself. so ig it should be a docked workspace. can you think of a better way
to design it?"

Builds on: layout-model.md (the screen frame: four edge docks around the column strip,
Docked/Floating, orientation), dock-column.md (docked columns inside a workspace),
`WindowRecord.multiView` (Leo 2026-10-21 item D: several workspaces side by side in one window),
tab-lifecycle.md (parked workspaces stay mounted).

## Recommendation in one paragraph

The window is the root layout. A window has a **frame**: up to four edge **docks** around a
**stage**. Each dock holds one ordinary workspace (a *docked workspace*); the stage shows the
workspace the sidebar selects. Switching workspaces changes only the stage; the docks stay. A
docked workspace is not a new kind of object: it is a workspace with every tab, pane, split,
column, row, docked column, shortcut, drag, undo and persistence rule it already has, because the
daemon cannot tell it apart from any other workspace. What is new is one per-window, client-side
record, `WindowRecord.docks`, and one pure placement function. The vocabulary, the edge set, the
Docked/Floating modes, the extent rule and the orientation rule are the screen frame's
(layout-model.md), one level up: a screen frames columns, a window frames workspaces.

## Vocabulary

| Word | Meaning |
| --- | --- |
| frame | the window's content area: a stage and up to four docks |
| stage | the frame's center; shows the selected workspace (or a `multiView` set) |
| dock | one edge of the frame (left, right, top, bottom) holding one workspace |
| docked workspace | a workspace held by a dock; an ordinary workspace in every other respect |
| Docked / Floating | dock mode: takes space from the stage, or floats over its edge (wire `docked` / `floating`) |
| hidden | a dock that keeps its workspace but takes no space and draws nothing (Toggle) |
| orientation | `column_major` (side docks own the corners, default) or `row_major` (top/bottom own them) |

## Designs compared

- **F, the window frame (chosen).** Docks name whole workspaces; the stage follows the sidebar.
- **S, sticky columns.** The user's first sketch, literally: a docked column that "follows" the
  window, moved into each workspace's screen on every switch.
- **N, a new dock container.** A window-level container with its own tabs, panes and splits that
  is not a workspace.
- **T, a free workspace tree.** Generalize `multiView` (a split tree of workspaces) with one leaf
  marked "follows the sidebar"; docks are just tree shapes.
- **D, daemon-owned docks.** Docks stored in the shared workspace tree.

| Question | F frame | S sticky | N container | T tree | D daemon |
| --- | --- | --- | --- | --- | --- |
| Same tab/pane/column/row model | yes, it is a workspace | yes | a second copy of every rule | yes | yes |
| Cost of a workspace switch | O(1): the stage swaps one view | O(panes): daemon move ops per switch, journaled | O(1) | O(1) | O(1) |
| Undo history | untouched by switches | every switch writes undo steps | separate | untouched | untouched |
| Hidden workspaces do no work (CLAUDE.md) | yes | no: a switch rewrites two layouts | yes | yes | yes |
| CLI/MCP/agents address it | as a workspace, by id | the column changes owner, ids move | new object kind everywhere | as a workspace | as a workspace |
| Per-edge toggle, Floating, extent | yes | yes | yes | no edges, no floating | yes |
| Other clients (iOS, a second Mac, TUI) | each window/client has its own frame | shows a column jumping between workspaces | new kind to render | each has its own | every client would show one Mac's window chrome |
| Change to today's code | one record field, placement, actions | new daemon op, races with automation | new model, every action twice | `multiView` + one leaf kind | daemon schema, spec, every client |

Strongest objection to each rejected design:

- S: the column has one owner workspace at a time, so "persists across switches" means moving
  it on every switch: daemon writes, journal churn, undo pollution, agents and the CLI seeing
  panes change workspace under them, and a race with any automation running in that column.
- N: a container that has tabs, panes, splits and columns but is not a workspace is a workspace
  under another name; every action, drop, focus and persistence rule would need a second path.
- T: the most general, but it has no edges, so "toggle the bottom dock", Floating, and a dock
  that hides without reflowing the stage do not exist. T stays available as `multiView`, and the
  stage may itself hold a `multiView` set (F contains T at the center).
- D: windows are frontend-local (cmux-tui-contract 2.6). A dock is window chrome, like the
  sidebar width; a phone or a second Mac attached to the same daemon must not grow docks.

## Model (F)

Per window, client view state in the personal window-state projection (`WindowRecord`,
schema unchanged: an optional field older builds ignore):

```
WindowRecord.docks: [WindowDock]?        // nil or empty: no frame
WindowDock {
  edge: left | right | top | bottom,
  workspace_key: WorkspaceKey,           // the docked workspace (listed by this window)
  mode: docked | floating,
  extent_permille: 100..=900,            // width (left/right) or height (top/bottom) of the frame
  hidden: bool                           // Toggle: kept, not drawn
}
WindowRecord.dock_orientation: column_major | row_major   // nil: column_major
WindowRecord.stage_key: WorkspaceKey?    // the stage's workspace while a dock has focus
```

cmux-tui uses the same record shape for its client view (one frame per TUI client), stored in its
own frontend projection, so a dock reads the same in both frontends.

Invariants:

| Id | Invariant |
| --- | --- |
| W1 | At most one dock per edge. Docking a workspace on an occupied edge replaces the old one (it goes back to the sidebar, not closed). |
| W2 | A workspace is in at most one place of one window: one dock, or the stage. Docking the stage's workspace moves the stage to the most recently shown other workspace (a new one when there is none). |
| W3 | A docked workspace is listed by its window (`workspace_keys`), so the sidebar shows it, marked with its edge; closing it or moving it to another window removes its dock in the same turn. |
| W4 | Selecting a docked workspace (sidebar, palette, CLI `workspace select`) focuses it in its dock and never moves it to the stage; a hidden dock shows again. |
| W5 | The stage shows the last selected workspace that is not docked (`stage_key` while a dock holds focus). |
| W6 | Extents are permille of the frame; each client clamps to its own maximum share: side docks at most 1/2 each (2/5 with both), bands at most 1/2 (1/3 with both), never below one pane's minimum. The record never stores points. |
| W7 | Orientation changes only corner ownership and dock lengths, never membership, order or extents (layout-model.md E7, one level up). |
| W8 | A hidden or Floating dock never resizes the stage: hiding, showing or floating a dock does no layout in the stage workspace (no terminal reflow). |

## Geometry (client, pure: `WindowFrameGeometry`)

- G1. Placement order follows orientation. Column-major: left and right docks take the full
  height first; top and bottom docks span between their inner edges. Row-major: top and bottom
  take the full width first; side docks span between them. Same rule as layout-model.md F1.
- G2. Docked: the stage ends one gap from the dock's inner edge. Floating: the stage keeps the
  full frame and the dock floats over its edge, inset one gap from the window edge, above every
  stage pane (V1). Hidden: not placed.
- G3. Clamping per W6, then rounding to whole points (`integral`), so a resize never leaves a
  half-pixel seam.
- G4. Hit testing: a click or drop inside a dock's frame belongs to the docked workspace; the
  stage under a Floating dock takes nothing there (dock-column.md D2, one level up).

## View

- V1. Each on-screen workspace is its own `WorkspaceContentController` view in the window's
  content host (the mechanism `multiView` uses): the focused one is `content`, the others are
  parked-but-drawn companions. A switch swaps the stage view only; the docks' views are not
  touched (no layout, no surface work).
- V2. Floating docks draw a Liquid Glass rim and shadow (`OverlaySurfaceView`, opaque under
  Reduce Transparency) and sit above the stage in z-order.
- V3. Hiding or showing a dock goes through the Motion gate (`Motion.panes`), and works with no
  animation (W8 means only the dock's own view moves).
- V4. Top pages (Home, Settings pages) fill the content area as today; the frame returns when a
  workspace shows (default picked for the prototype: Home already has its own dock).

## Focus

- K1. A press in a docked workspace focuses it first (`focusOnScreenWorkspace`, today's
  `multiView` path), so focus, titlebar and actions follow the workspace you type in.
- K2. Cmd-Opt-arrows stay inside the focused workspace in the prototype; crossing from the
  stage's edge pane into the dock is listed under "Next".
- K3. Automation never moves focus: CLI/MCP dock actions change the frame without focusing
  unless they say `focus: true` (socket focus policy).

## Actions (palette, CLI, MCP; no default shortcuts)

| Action id | Title | CLI | Effect |
| --- | --- | --- | --- |
| `workspace.dockLeft` / `Right` / `Top` / `Bottom` | Dock Workspace Left/Right/Top/Bottom | `workspace dock-left` … | the target workspace (default: focused) docks on that edge of its window (W1, W2) |
| `workspace.undock` | Undock Workspace | `workspace undock` | the docked workspace becomes the stage's workspace |
| `window.toggleDockLeft` / `Right` / `Top` / `Bottom` | Toggle Left/Right/Top/Bottom Dock | `window toggle-dock-left` … | shows/hides that dock; with no dock there, docks a new workspace (same directory) on that edge: off by default, toggled per edge |
| `workspace.toggleDockFloating` | Float Docked Workspace | `workspace toggle-dock-floating` | Docked <-> Floating for the target's dock |
| `window.toggleDockOrientation` | Toggle Dock Corners | `window toggle-dock-orientation` | column-major <-> row-major (W7) |

MCP follows the CLI (`action-surfaces.json`). Every action is disabled with a reason while
`window.dockedWorkspaces` is off. Context menus: the workspace row menu (Move folder) holds Dock
Left/Right/Top/Bottom and Undock.

## Drag and drop

- DD1. Tabs drag into and out of a docked workspace's panes exactly as between any two on-screen
  workspaces (`content(atScreen:)` resolves the dock under the pointer; the move is the daemon's
  cross-workspace `move-tab`).
- DD2. Next: a sidebar row dropped on a window edge band docks that workspace there; a tab
  dropped on the band docks a new workspace holding it.

## Persistence

`docks`, `dock_orientation` and `stage_key` save with the window record on settle (same CAS path
as the sidebar width). A relaunch mounts each docked workspace as a parked-but-drawn companion. A
record whose docked workspace is gone drops that dock (W3); a record from a build without docks
has none. Hibernation counts docked workspaces as shown (they are on screen) unless hidden.

## Clashes checked

- Right sidebar (a501): outside the content host, unchanged; docks are inside the main pane card.
- Home's pinned dock: a top page; V4 keeps them apart.
- Docked columns (dock-column.md): inside a workspace; a docked workspace may have its own docked
  columns, which dock to its frame rect, not the window.
- Pane tab-bar placement (a757): per pane; unaffected.
- `multiView`: the stage may hold a `multiView` set; docks are carved first.

## Prototypes (Debug Settings > Window, `window.dockedWorkspaces`)

1. **Docked edges**: Dock Workspace Left/Right/Top/Bottom take space; the stage switches with the sidebar.
2. **Floating drawer**: a dock in Floating mode floats over the stage; Toggle hides/shows it with
   no stage reflow (W8), like a per-window drop-down terminal.
3. **Row-major corners**: the same docks with top/bottom owning the corners.

cmux-tui: the same frame in the TUI client (docks around the active workspace's screen,
persisted per client), with the same action names in its menu and keymap.

## Next (after the prototype)

Edge drop bands (DD2), focus crossing (K2), a sidebar "Docked" section, resize handles on dock
inner edges (today extent changes through `extent` arguments and cmux.json), and docks around top
pages if people want them.

## The window dock and the Chief window dock (2026-11-05)

User (verbatim): "when i click it from chief, it will bring me to workspace, but with the chief still on the left,
and workspace on the right … we travel to that workspace but the chief UI part does not change at all, state of
chief UI part does not change at all, so if i have typed stuff, the typed stuff is still there, if i have scrolled in
chief ui, im still scrolled there"; "make cmd + i open the chief dock from now on"; "ensure we make window dock
generalizable, such that you can just drag panes in there, but have same mode as home chief, such that there can make
it have no tabbar, ensure cmd shift p actions for it too".

- The window dock is this design's dock (F): a workspace held at a window edge. Nothing new in the daemon:
  `WindowRecord.docks` gains `hide_tab_bar`.
- The Chief panel (user 2026-11-06: "docked Chief is a separate mode that never appears in Home"; "maybe we should
  have windowed chief instead, where chief floats in the window"): Home never docks as a workspace. The panel is the
  Chief chat only (Home's Chief tab view, borrowed while the panel shows and given back to Home's pane after: same
  instance, so draft and scroll are kept), with none of Home's other panes. It is `ChiefPanel` in
  `WindowState.chiefPanel`, saved as `WindowRecord.chief_panel`.
  - Floating (the default): over the stage, dragged by its bar, resized at its rim, its place kept as fractions of
    the content area. Esc (while the Chief is not working) and Cmd-I hide it.
  - Docked: the Dock button in its bar, or Dock Workspace Left/Right/Top/Bottom run on Home, docks it at that edge as
    a Chief-only pane; the stage takes the rest. Float (the same button), Undock Chief
    (`home.undockChief`: palette, the Chief pane's more menu, `cmux home undock-chief`) or Undock Workspace on Home
    floats it again.
  - It never shows over Home, floating or docked (`ChiefPanel.isShown(stage:home:)`).
- It opens only on purpose: a workspace, tab, agent link or subagent pill clicked in the Chief while Home shows
  (`WindowDockActions.chiefLinkWillOpen`, `WindowDockFrame.armChiefPanel`), whose next show in this window opens the
  panel floating, also when the person docked it before (cmux#37372: no link click docks the Chief) (the arm lapses after 10 s, so a later sidebar pick shows no Chief); only with `home.chiefDock.openBeside` on,
  which is off by default (cmux#45889: a link opens only its target), or Show/Hide Chief (`home.openChiefDock`, Cmd-I, rebindable; on Home it focuses the message box). A workspace
  opened any other way (sidebar, Cmd-P, switch, restore, launch, new window) shows no Chief. A relaunch never
  reopens it, and a Home dock an older build saved (by a link or by Cmd-I) is dropped (cmux#37365: the Chief is
  never pinned on screen at launch).
- Pane focus moves (Cmd-Ctrl-H/J/K/L, Cmd-Option-arrows) go from the stage's edge into the panel when it lies that
  way, and from the panel back to the stage (`moveFocusIntoChiefPanel`, `moveFocusFromChiefPanel`).
- A stage switch never touches a dock: the docked view is not hidden, moved or re-mapped (W8 extended to switches).
- Per dock, the Home Chief pane's no-tab-bar mode: a pane of the dock showing one tab draws no tab bar; a second tab
  dragged in brings it back (`WindowDocks.Dock.hidesTabBar`, read in `PaneController.structure`).
- Panes move in with Move Pane to Dock (or a new docked workspace when the window has none) and drag in and out
  as between any two workspaces on screen (DD1).
- Palette: Show/Hide Chief, Move Pane to Dock, Move Dock to Left/Right/Top/Bottom, Show or Hide Dock, Show or Hide
  Dock Tab Bar, Focus Dock (CLI `home open-chief-dock`, `pane move-to-dock`, `window dock-edge-*`,
  `window toggle-dock`, `window toggle-dock-tab-bar`, `window focus-dock`).
- Code: the frame operations (`WindowDockFrame+Operations`) and every dock action (`WindowDockActions`) are
  CmuxNextDaemonService's (`WindowDock/`); the App gives them one-line forwards (`WindowController: WindowDockFrame`,
  `AppServices+WindowDockHost`).

## The Dock sidebar (cmux#74660, 2026-12-04)

User (Austin, verbatim): "we should add the dock back to cmux next like we have for cmux classic, cmd opt b should be
the shortcut to open the right sidebar (with just the dock)".

- Classic's Dock was a right-sidebar tab holding a split area of terminals and pages, seeded from
  `~/.config/cmux/dock.json` and persisted per window in `session-<bundle>.json` (`window.dock`), and ⌥⌘B was
  classic's Toggle Right Sidebar. NEXT's right sidebar is gone; the right window dock is its place: a workspace at
  the window's right edge, 30% wide, that stays when the stage switches.
- `window.toggleDockRight` (Toggle Right Dock) defaults to ⌥⌘B (in the Rust action catalog, with an immediate
  default shortcut on the bound Swift action and a View menu item directly beneath Toggle Left Sidebar so both the
  shortcut and menu item work immediately and after the FFI re-pin).
- Classic workspace migration (`cmux-classic-import` + `AppOnboardingServices+ClassicMigration`): when importing
  workspaces from cmux Classic, each window's saved `window.dock` is imported into that window's right dock,
  **hidden by default** (`hidden: true`) until the user presses ⌥⌘B.
- On a window with no right dock yet, pressing ⌥⌘B opens a Dock workspace seeded in priority order from:
  1. NEXT's `dock.json` beside the settings file (`~/.config/cmux-next/dock.json`; a DEV build's own folder),
  2. Classic's `~/.config/cmux/dock.json` (read-only; isolated via `CMUX_NEXT_CLASSIC_IMPORT_DIR` on DEV builds),
  3. Classic's newest `session-<bundle>.json` (`window.dock` split/pane layout),
  4. One plain terminal, as before.
- The Dock's workspace has kind `dock` (`workspace-kind-dock-v1`, cmux-tui `state/dock_kind.rs`): it is window chrome,
  not one of the person's workspaces, so no list shows it — the Mac's sidebar (`SidebarMapping`, beside
  `WindowState.sidebarMembers`), the phone's Workspaces list, `workspace.list` (CLI, MCP, SDKs) and the Cloud host
  replica. The empty Dock page's create sends `create-workspace {kind: "dock"}`; the window record mirror sends
  `docks[].sidebar_panel`, which marks a Dock made before the kind (or seeded with terminals) once, in the record's
  commit. A workspace docked by hand (Dock Workspace Left/Right/Top/Bottom) stays a normal, listed workspace (W3).
- Code: `DockConfig`, `ClassicDockSnapshot`, `DockSidebarSeed`, `WorkspaceBlueprintBuilder`
  (`CmuxNextDaemonService/WindowDock`), `WindowDockFrame`, `WindowDockFrame+Operations`, `WindowDockActions`,
  `WindowController+MultiView`, `cmux-classic-import` (`decode.rs`, `plan.rs`).
