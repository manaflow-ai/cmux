# cmux next: pane keys (Ctrl-Shift-HJKL), one model

Status: landed 2026-11-08 (resize rule); splits and rows changed 2026-11-11 (see "Splits follow the arrow"); every
resize key replaced by one rule 2026-12-04 (see "One edge"; the sections after it are history); at the window's edge the other edge follows the arrow since
2026-12-06 (see "The divider follows the arrow"). Owner: Chief subagent
"Pane move model redesign".
User (2026-11-07): "behavior of ctrl shift hjkl is still unintuitive to me, with regards to splits and
columns, from first principles what is the most sensible way to do this? maybe there's a better
abstraction than splits and columns".

## The divider follows the arrow (2026-12-06)

User (2026-12-05, mega-1205 with "One edge" below): "ctrl shift hjkl behavior in this build feels weird".

Cause: the **Wall** rule below. At the window's edge the pane grew across its other edge, so that edge moved against the
arrow. On a split screen H on the left pane moved the divider right, the same as L; L on the right pane moved it left,
the same as H. The opposite key on the same pane was never the press back. This is the 2026-11-11 complaint ("ctrl shift
hl ... sizes things the wrong way") again, at every window edge.

**Rule now.** Every press moves an edge in the arrow's direction, one step (tmux `resize-pane`, Ghostty `resize_split`,
kitty and WezTerm): the focused pane's edge on the arrow's side, outward, as in "One edge"; when that side is the
window's edge, the pane's **other** edge, inward. So on two panes H always moves the divider between them left and L
right, whichever pane has the focus, and the opposite key is the press back. Lawrence's 2026-12-04 case keeps its fix:
L on the right pane of a split in a column with a column after it widens the column.

Changes against the table below: a **wall** row now makes the pane smaller (the divider on its other side follows the
arrow); a docked side dock's outer key narrows it; the first row's K and the last row's J move the row edge up / down;
L on a full-width lone column beside a left docked dock grows the dock, H on one beside a right docked dock grows that
dock. Rows without a wall do not change. Tests: `KeyboardResizeSplitDividerTests` (including H and L move the divider
opposite ways from either pane), `KeyboardResizeGrowShrinkTests`, `KeyboardResizeArrowDirectionTests`,
`KeyboardResizeLoneColumnBesideDockTests`, `KeyboardResizeRowsTests`.

## One edge (2026-12-04)

User (2026-12-04): "ctrl hjkl behavior for resizing sometimes feels confusing, i think our concept of columns and
splits needs to be better somehow do you know how? like sometimes im in a column in the right split and i do cmd ctrl
l and it gets smaller which feels unintuitive, like perhaps if you are on the right most one or left most one, we
should make it resize the split and the column at the same time, with same logic extrapolated to rows". At the
window's edge: "maybe make it bigger".

Cause: the split rule below took priority over the column rule. L on the right pane of a split inside a column moved
the split's divider right, so the focused pane got smaller.

**Rule.** Resize Pane Left / Right / Up / Down (Ctrl-Shift-H / L / K / J, Ctrl-Cmd arrows) moves the focused pane's
edge on the arrow's side outward, one step. The edge can be a split divider, a strip column's edge, a row edge or a
dock's inner edge. The focused pane grows. Only the pane across that edge gets smaller. Every other pane keeps its
pixel size: the app sets the ratios of the splits whose container moved so that their other children keep their
extent (`ShownResizeRange.ratiosKeepingOtherPanes`, sent in the same transaction as the press). So L on the rightmost
pane of a split in a column widens the column, and the split's left pane stays where it is.

- **Wall.** When the edge on the arrow's side is the window's own edge, the pane grows across its other edge. The
  pane's own key never makes it smaller. To make a pane smaller, grow its neighbor.
- **Free edge.** An edge with no pane across it (the open right end of a lone strip column, the inner edge of an
  overlay side dock) moves outward on its own key. From the window's edge it follows the arrow: H narrows a lone
  column, as before.
- **Docks.** A docked side dock is the pane across the strip's end. A top or bottom dock is the pane across the strip's
  top or bottom. The column beside a dock shrinks it. On the dock, its inner edge grows it, and its outer edge is a
  wall (so it grows it too).
- **Limit.** An edge at its limit (a minimum pane size, the widest share, the edge of the part of the strip the
  window shows) refuses the press. No other edge moves instead.
- **Press back.** The opposite key on the same pane is no longer the undo. The press back is the same key on the pane
  across the edge (H on the right pane, then L on the left pane).

| Focused pane | H | L | K / J |
| --- | --- | --- | --- |
| Left pane of a split, split screen | grows across its right edge (wall) | divider right | refused |
| Right pane of a split, split screen | divider left | grows across its left edge (wall) | refused |
| Right pane of a split in a strip column with a column after it | divider left | column trade: the column grows, the split's left pane keeps its width | column fills the height: refused |
| Left pane of a split in a middle strip column | column trade: the column grows left, the right pane keeps its width | divider right | same |
| Lone strip column narrower than the window | narrows (free edge follows the arrow); beside a left docked dock, the dock shrinks | widens into the empty area (free edge), beside a docked dock too | refused |
| Lone strip column at full width | narrows (its free right edge follows the arrow) | refused; the right pane of a split in it grows across its left edge | refused |
| First / last strip column | grows across its right / left edge (trade) | same | refused |
| Lone column beside a docked side dock | the dock shrinks (dock on the left) | the dock shrinks (dock on the right, once the column fills the strip); the other key grows the column across the dock's edge too | refused |
| First / last of several strip columns beside a docked side dock | the strip's end is a wall: the column grows across its other edge (a dock width change would rescale every strip column, as their widths are shares of the strip) | same | refused |
| Docked side dock | grows (inner edge, or wall then inner edge) | grows | refused (rows in a lone side dock still move) |
| Overlay side dock | its inner edge is free: the inner key grows it, the outer key (wall) narrows it | same | refused |
| Top / bottom dock | refused | refused | grows (inner edge or wall) |
| Row (rows-v1) | horizontal rule of its column | same | the row edge on the arrow's side moves out; the first row's K and the last row's J grow the row across its other edge |

Notes and limits:

- The logic is in Swift (`PaneResize`, `ShownResizeRange`), not in the Rust reducer: it reads the shown geometry
  (pixel minimums, the camera) that only the app has. The Rust FFI rules (trade, row heights, dock width, ratio and
  column width ranges) did not change.
- Splits inside rows get no kept ratios: a row change goes through `LayoutModel.setRowHeights`, not a transaction of
  ratios and widths.
- A strip column whose width change moves the camera (it narrows on its own beside a full-width column) keeps its
  split ratios: which of its edges a person sees move depends on the camera.
- In a row-major orientation a side dock's top and bottom edges are walls.
- A scrolling row stack (rows-v1 heights above 1000 permille) sizes the upper row of an edge alone (the Rust row rule):
  K on a lower row shrinks the row above it, and the focused row slides up without growing. A trade there needs the
  rule to trade in scrolling stacks too (a Rust change, not in this one).
- A press steps from the size the screen shows and stops at the size it can show: a top or bottom dock inside its
  panes' minimum and its share of the window (`ShownResizeRange.bandHeight`), a side dock inside `dockWidth`, a last
  column narrowing on its own only where the window shows it (`ShownResizeRange.shows`).

Tests: `KeyboardResizeGrowShrinkTests` (one row per container case: the edge on the key's side moves out, the opposite
side stays, only the panes across the edge get smaller), `KeyboardResizeSplitDividerTests`, the
`KeyboardResizeArrowDirectionTests` suites, `KeyboardResizeLastColumnScrollTests`,
`KeyboardResizeLoneColumnBesideDockTests`, `KeyboardResizeShownLimitTests` and the `KeyboardResizeRows*` suites.

## Splits follow the arrow (2026-11-11)

User (2026-11-11): "ctrl shift hl behavior is unintuitive when i'm in a column, i think it sizes things the wrong
way?? like inside a single column?" The grow/shrink rule below made Ctrl-Shift-H on the right pane of a side-by-side
split (in a screen or inside a column) move the divider **right**: the pane got narrower, against the arrow.

Rule now, two cases:

1. **A split around the focused pane along the arrow's axis** (inside a screen, a column or a row), and a **rows-v1 row
   edge**: the nearest such divider moves **in the arrow's direction**, whichever side of it the pane is on (tmux,
   Ghostty `resize_split`). H / L never move a stacked (vertical) split; K / J never move a side-by-side one. A divider
   at its limit refuses the press; the key never falls back to the column's edge or another split.
2. **No such split** (a strip column or a dock with no side-by-side split around the pane): the grow/shrink rule below
   stays, niri's column width +/-: L / J make the column or dock wider / taller, H / K narrower / shorter.

Why the split: a divider between two panes is something a person sees and pushes; a strip column is a width (niri),
and its last column's left edge moving left on L is the column growing. Cost: a pane inside a column's split no longer
widens its column from the keyboard (drag the column edge, or focus a pane with no side-by-side split). Tests:
`KeyboardResizeSplitDividerTests` (one column split both panes, split screen, middle/last column split, stack over a
pair, middle of three, stacked column J/K, H/L never touch a stack, divider at its limit refused, rows).

**Last column beside a full-width one (2026-11-12).** A new column opened beside a screen that fills the strip shows
at the window's right edge with the full-width column partly scrolled off. A trade there has no width to give (the
full-width column is at its widest share) and never moves the camera, so Ctrl-Shift-H was refused. Now the last
column with no trade to make gets wider or narrower on its own; the strip keeps it at the window's right edge, so its
left edge still follows the press. Test: `KeyboardResizeLastColumnScrollTests`. Capture scenes:
`scripts/cmux-next/media/states/pane-keys-hjkl-resize.json` and `pane-keys-hjkl-splits.json`.

**Lone column beside a docked dock (2026-11-23).** Lawrence's video (Chief's chat docked left, one browser column
beside it): Ctrl-Shift-H with the chat focused moved the divider between them left, but with the browser focused the
same key narrowed the browser across its far right edge, leaving an empty area at the window's right edge, while the
divider a person sees stayed still. Since #34123 a lone strip column always sized itself on its own. Now a lone column
beside a docked side dock moves the dock's inner edge in the arrow's direction (the left dock when both are docked),
as a split's divider does; beside a left dock that is exactly what the dock focused does. Its far edge stays at the
window's edge. (A right dock focused keeps grow/shrink, so there H with the dock focused moves the edge right and with
the column focused left; making docks follow the arrow too is a separate change.) A lone column with no docked dock still sizes
itself. Test: `KeyboardResizeLoneColumnBesideDockTests`.

The tables below describe 2026-11-08; their split and row rows are replaced by case 1.

## What Ctrl-Shift-HJKL is today

Ctrl-Shift-H/J/K/L is **Resize Pane** (`resizePaneLeft/Down/Up/Right`, aliases Ctrl-Cmd-arrows,
Ghostty's `resize_split` keys). It is not a move key. Focus is Ctrl-Cmd-HJKL / Cmd-Opt-arrows. Moving a
tab is `moveSurfaceToPane*`; moving a column is `column.moveLeft/Right`.

Two rules shipped before this change, and each was mixed:

| Date | Strip column | Split inside a screen or column | Result a person sees |
| --- | --- | --- | --- |
| before 2026-11-03 | Right grows the focused column (its own width) | Right moves the divider right | Right grows a column but shrinks the right pane of a split |
| #34123, 2026-11-03 | Right moves the divider right (trade with the neighbor) | Right moves the divider right | Right shrinks the last column, the right pane, a right dock and the last row; a pane inside a column's split can never widen its column |

The second rule is tmux's and Ghostty's ("move the divider in the arrow's direction"). It needs the person
to know on which side of the divider they stand. In a strip of columns this goes wrong often: the focused
column is usually the last one (new columns open at the end), so Right shrinks what the person looks at.

## The abstraction

The layout is already the right one, and it stays: a screen is a horizontal **strip of columns**; a
column is a vertical **stack of rows** (rows-v1); a row holds a split tree (plans/cmux-next/rows.md,
option (c), the niri/PaperWM shape). What was missing is one rule that reads the same at every level.

Every pane is a rectangle with four edges. Each edge is one of: a split divider, a column edge, a row
edge, a dock's inner edge, or the screen's own edge. The keys act on the **focused pane**, not on a
divider:

> **Ctrl-Shift-L / J make the focused pane one step wider / taller. Ctrl-Shift-H / K make it one step
> narrower / shorter.** The pane's right (bottom) edge moves. When that edge is the screen's own, its
> left (top) edge moves instead. Only the two sides of the edge that moves change size; the press back
> moves the same edge back to the same pixel.

This is vim's `Ctrl-W >` / `<` / `+` / `-`, i3's `resize grow|shrink width|height`, niri's
`set-column-width +10%` / `set-window-height +10%`, and Zellij's `Resize Increase`. It is the rule a
person can apply without looking at the tree.

The step stays 5% of the split or of the strip width. A press stops at a pane's minimum, at the strip
part the window shows, and at a dock's share cap; it never changes the model without moving a pixel
(RESIZE KEYS K1).

## Move table (one row per case)

"Grow" is Ctrl-Shift-L for width and Ctrl-Shift-J for height. "Shrink" (H / K) moves the same edge back.

| Case | Edge that moves on grow | Before (#34123) on L / J | Test row |
| --- | --- | --- | --- |
| Split screen, left pane | its right edge (divider) moves right | same | split screen, left pane |
| Split screen, right pane | its left edge moves left (pane grows) | divider moved right: pane **shrank** | split screen, right pane |
| Split screen, top / bottom pane | bottom edge down / top edge up | bottom pane **shrank** | split screen, top/bottom pane |
| Split screen, middle of three | its right edge (nearest divider on that side) | same | split screen, middle of three |
| Strip, first or middle column | its right edge; trades width with the next column; camera and other columns stay | same | strip, first/middle column |
| Strip, last column | its left edge moves left; trades with the previous column | column **shrank** | strip, last column |
| Strip, one column | its right edge (the column alone gets wider), after any split inside it | same | strip, one column; one full-width column split |
| Column split, left pane | the inner divider | same | column split, left pane of a column |
| Column split, right pane, not the last column | the **column's** right edge (the column widens; the inner split keeps its ratio, so the pane grows by its share) | moved the inner divider: pane shrank, column could not widen | column split, right pane of a middle column |
| Column split, right pane, last column | the inner divider moves left | pane shrank | column split, right pane of the last column |
| Stacked column (vertical split), top / bottom pane | bottom edge / top edge | bottom pane shrank | stacked column, top/bottom pane |
| Rows (rows-v1), upper row / last row | row edge below / row edge above | last row shrank | rows, upper/last row |
| Left dock | its inner (right) edge | same | left dock |
| Right dock | its inner (left) edge moves left: dock grows | dock **shrank** | right dock |
| Top dock | its inner (bottom) edge | same | top dock |
| Bottom dock | its inner (top) edge moves up: dock grows | Up grew it, Down shrank it | bottom dock |
| Lone pane on a split screen | none: every key is refused | same | lone pane |
| Full-height strip column, J / K | none: refused (no rows) | same | full-height column |
| Home (top page or docked Chief) | none: Home has no layout panes; the keys go to Home's own bindings | same | (no layout) |

Every row is reversible: grow then shrink, or shrink then grow, puts every pane on the same pixel
(test `thePressBackPutsEveryPaneWhereItWas`). Edges are tried nearest first: a split divider on the far
side, then the container's far edge (column, row, dock), then a split divider on the near side, then the
container's near edge. An edge at its limit refuses the press; the key never jumps to another edge.

Code: `PaneResize.change` (Packages/macOS/CmuxNext/Sources/CmuxNextBridge/PaneResize.swift).
Tests: `KeyboardResizeGrowShrinkTests` (one row per table row) and the updated keyboard resize suites.

## Checked against other tools

| Tool | Resize rule | Move rule |
| --- | --- | --- |
| tmux | `resize-pane -L/-R/-U/-D`: moves the border in that direction (the old cmux rule) | `swap-pane`, `join-pane` |
| Ghostty | `resize_split:right`: divider in that direction (the old cmux rule) | none |
| vim | `Ctrl-W >` / `<`: current window wider / narrower, whatever its place (the new rule) | `Ctrl-W H/J/K/L`: window to the far edge |
| i3 / sway | `resize grow/shrink width/height`: focused container, i3 picks the side (the new rule) | `move left/right`: into the neighbor container, or out at the edge |
| niri / PaperWM | column width +/-, window height +/- (the new rule; widths are the column's own) | `consume-or-expel-window-left/right`: into the neighbor column's stack, or out as a new column |

## Moving panes (not changed here)

Chief's brief asked for Ctrl-Shift-H/L to **move** the focused pane between columns (niri's
consume-or-expel). Default not taken, because Ctrl-Shift-HJKL is the resize key the person uses and asked
to be pixel perfect (P0 RESIZE KEYS, 2026-11-02); a move on the same keys would remove resize and leave
the complaint in place. The move model, when it gets keys of its own:

| Key (proposal) | Pane in a stack of 2+ | Pane alone in its column | At the strip's edge |
| --- | --- | --- | --- |
| Move Left / Right | leaves its stack, joins the neighbor column's stack at the same height | joins the neighbor column's stack (its column closes) | becomes a new column at that edge |
| Move Up / Down | swaps with the pane above / below in its column | refused | refused |

Reverse of a join is an expel to a new column, so Left then Right is exact only if the expel restores the
old column width (the daemon keeps the closed column's width for that). This needs a daemon operation
(`cmux-layout-reducer`: move a pane to a column at an index) and is follow-up work.

## Motion

A key resize already animates as a spring of the moving edge (SplitMotion, FRAME OWNER S1-S4) and lands
in one frame under Reduce Motion (`reduceMotionOverride`, `NSWorkspace.accessibilityDisplayShouldReduceMotion`).
This change only picks a different edge, so no motion code changed.
