# Ghostty Fork Changes (manaflow-ai/ghostty)

This repo uses a fork of Ghostty for local patches that aren't upstream yet.
When we change the fork, update this document and the parent submodule SHA.

## Fork update checklist

1) Make changes in `ghostty/`.
2) Commit and push to `manaflow-ai/ghostty`.
3) Update this file with the new change summary + conflict notes.
4) In the parent repo: `git add ghostty` and commit the submodule SHA.

## Current fork changes

### A column resize keeps the rows of a frame that the program repaints from the top row (ghostty-next)

- Fork PR manaflow-ai/ghostty-next#106 on `accba6518`, merged to `release/cmux-vt-1.0.1-cell-bg` as `ccec94a0c`. The
  pin is `ccec94a0c`. GhosttyNextKit `xcframework-ccec94a0c5e22d7c10802e7c83c386271a5b649d-apple-v6` (zip sha256 `ff264ddf1f10026e5c19c25af3ac9dbc099a0b46feb2b72e051a385a93ffbf72`, run 49767633831). No C API
  change: the rule runs under the option of the row rule below (`GHOSTTY_TERMINAL_OPT_RESIZE_ANCHORS_FRAME_BOTTOM`),
  so it is on for every cmux-tui terminal and every app surface.
- The pin also takes fork PR manaflow-ai/ghostty-next#105 (`accba6518`): overwriting a wrapped wide char clears the
  spacer head at the end of the row above and marks that row dirty (found by cmux's render differential, #84380).
- What: the terminal learns that the program on the primary screen repaints from the top row
  (`Terminal.flags.program_repaints_from_top`): after a grid change the program drew a whole picture that reached
  row 0 and did not scroll (`Terminal.ProgramRedraw.drew_top`), or, in a synchronized update, a picture from row 0
  that fed lines on the last row (a picture that got taller; `ProgramRedraw.overflow`). `Terminal.resize` and the
  reflow preview read it through `Terminal.programRepaintAnswer`. With that, the option on, text on a row below the
  cursor row and at most one blank row below that text, a change of the column count keeps each row of the active
  area as one row that ends its line (`PageList.Resize.frame_repaints`, `ReflowCursor.RowMode.keep`): fewer columns
  cut it at the new width, more columns leave it as it is. The first row of the active area stays the first row (the
  blank last row comes back as padding). Rows in scrollback reflow as before.
- Why: a program that draws its whole picture on the primary screen (an agent's inline renderer) answers a resize
  with a repaint of the visible rows, laid out for the new width, and counts on the rows above them being in
  scrollback once. The column reflow wrapped each wide row on the screen (a table border, a rule) onto a second row,
  so the active area slid down and the top rows of the old picture became scrollback; the repaint then showed them
  again. A divider drag of twelve steps of four columns and back (169 to 121 to 169 columns, a recorded session of
  Claude Code 2.1.348) grew a turn of 152 rows to 481 rows at the narrowest width and left 311 rows, with 33 extra
  copies of rows and rows of two layouts joined on one line. With the rule the same bytes leave 172 rows and no
  joined row.
- What stops it: a shell prompt mark (OSC 133;A), a full reset, a line feed that scrolls the whole primary screen
  outside a synchronized update (plain output, which no repaint replaces; `Terminal.programIndex`), or two resizes
  in a row that the program answered with a whole picture that did not reach row 0 (an inline viewport that repaints
  only its own rows, whose static rows above it must rewrap and not be cut). Fewer columns and more rows in one
  resize rewrap as before: the rows that come back out of scrollback would be cut for good under a program that
  repaints only a region. A switch of the screen does not end the rule: it drops only an answer that is not complete
  yet (the picture on the screen the program leaves does not count for the other one), so a program that opens the
  alternate screen and comes back keeps it.
- A resize turns synchronized output off. When it lands inside the program's update, the rest of that update is
  not plain output: `ProgramRedraw.sync_cut` (set by `Terminal.programSyncCut` in `resize` and in the reset timer)
  is a budget of line feeds, twice the grid's rows, that the program's next change of mode 2026 ends.
  `Termio.swapTerminalLocked` carries the program's answer to the terminal it restores.
- Limits: the first resize after a program starts is not covered (the terminal has seen no answer yet), so it
  leaves one copy of the rows that wrapped. A terminal built again from a VT replay has not learned it either (a
  daemon mirror after each host resize, which takes the host's rows; a host that adopted its terminal after a
  restart, until the program answers one resize). A picture shorter than the screen (more than one blank row
  below it) rewraps. The program still pushes rows of a narrower layout into scrollback when its picture gets
  taller, and they stay there when the pane gets wider again: the terminal cannot tell which rows those replace.
  A program that sends line feeds on the last row outside a synchronized update is covered only from the second
  step of a drag. In a shell with no prompt marks, after such a program ended, a tool that puts text below the
  cursor down to the last row with no line feed there gets its rows cut at a narrower width.
- The lib-vt stream handler now feeds `Terminal.ProgramRedraw` as the app's handler does: `setMode` calls
  `programSyncUpdate` for mode 2026, and `ghostty_terminal_vt_write` and `ghostty_terminal_vt_write_until` call
  `programOutputEnd` at the end of the input. Before, `programDrewGrid` was always false in a libghostty-vt
  embedder.
- Conflict notes: `src/terminal/PageList.zig` (`resizeCols`: `frame`, `active_top` also tracked for a frame, the
  `in_frame` state of the reflow loop; `ReflowCursor.reflowRow` takes a `RowMode`), `src/terminal/Terminal.zig`
  (`ProgramRedraw.first_row`, `drew_top`, `resized`, `overflow`, `sync_cut` and `end`; `programIndex`;
  `programSyncCut`; `programRepaintAnswer`; `resize`; `fullReset`; `semanticPrompt`; `switchScreen`;
  `setCursorPos`; `eraseDisplay`), `src/terminal/Screen.zig` (`Resize.frame_repaints`),
  `src/terminal/stream_terminal.zig` (`setMode`), `src/terminal/c/terminal.zig` (`vt_write`, `vt_write_until`),
  `src/renderer/ReflowPreview.zig` (the preview takes `programRepaintAnswer`) and `src/termio/Termio.zig`
  (`swapTerminalLocked` carries the answer; `resetSynchronizedOutput` calls `programSyncCut`).

### A row resize keeps the end of a frame drawn below the cursor at the bottom (ghostty-next, opt-in)

- Fork PR manaflow-ai/ghostty-next#103 on `eec9bac44`, merged to `release/cmux-vt-1.0.1-cell-bg` as `75b1fa096`. The
  pin is `75b1fa096`. GhosttyNextKit `xcframework-75b1fa096ece582a98cc4e8b2dbc32beb3d8281b-apple-v6` (zip sha256 `90904c5553dd4e487d2c71a3d1885416a8b493d437bb12a3747b81d3dae38e38`, run 48308315629). New C API
  option `GHOSTTY_TERMINAL_OPT_RESIZE_ANCHORS_FRAME_BOTTOM` (1029), `Terminal.flags.resize_anchors_frame_bottom`,
  `PageList.Resize.anchor_frame_bottom`, default off. cmux-tui's `ghostty-vt` turns it on for every terminal (host and
  daemon mirrors); the app's surfaces turn it on in `src/termio/Manual.zig` (`Termio.swapTerminalLocked` keeps it on a
  terminal swap), and the reflow preview's copy takes the live terminal's value (`ReflowPreview.snapshot`).
- What: with the option on and text on a row below the cursor row (primary screen only), fewer rows never trim the
  first blank row below that text (`trimTrailingBlankRows` gets at most `blank - 1`), and more rows pull scrollback
  when at most one blank row is below the text, as if the cursor were on the last row. The pull takes only rows the
  running command drew: it stops below the last row a shell marked as its prompt (OSC 133, `frameRowsInHistory`) and
  blank rows fill the rest. A shell prompt (blank rows below its cursor) and a frame that does not reach the bottom
  keep the rules they had. `resize_pull_scrollback` off still keeps rows in scrollback.
- Why: a program that draws its whole picture on the primary screen, parks the cursor above the picture's end (an
  input line with status rows below it) and repaints only the visible rows after a resize counts on every row above
  them being in scrollback once. The trim took the picture's blank last row, so each shrink sent one row fewer to
  scrollback and the repaint dropped that row for good (ten single-row steps of a divider drag: ten rows). A grow
  added blank rows below and pulled nothing, so the repaint showed rows that were still in scrollback (a pane that
  grew 16 rows: 16 rows twice). A change of the column count has its own rule (the section above).
- Why the pull stops at the prompt row: a program whose picture is taller than the old row count and shorter than
  the new one clears the screen and paints the whole picture from the top. Rows older than the picture that came
  back above it were erased (a recorded session, 30 -> 63 rows, a picture of about 45 rows below 100 rows of shell
  output: 17 of those rows gone). With the bound the picture's own rows come back and the repaint finds them.
- Limits: a row is blank when it has no text (a row with only a background color is blank). With no prompt mark
  above the picture (a shell without OSC 133, or older output of the same command), more rows also pull rows older
  than the picture, and the repaint described above drops them from scrollback. A terminal that cmux-tui builds
  again from a VT replay is in that state until the shell's next prompt, because the replay carries no OSC 133
  marks (a daemon that starts again and adopts its terminals; with a host process per terminal also the daemon's
  mirror after a park or a reconnect, while the host keeps its marks, so the two can pull a different number of
  rows until the next replay). The app's surface takes the daemon's screen and history check at every resize
  (`ghostty_surface_restore_snapshot_local_history`), so a surface that disagrees gets the daemon's rows. The
  column reflow runs before the row change, so a column change in the same resize that adds blank rows below the
  text pulls nothing.
- A second copy of the rule: the phone's terminal projection computes the rows a resize keeps itself
  (`cmux-tui/crates/cmux-terminal-projection/src/resize_rows.rs`, `Shape::rows_changed`), and its parity test
  compares that with a real resize (`cargo test -p cmux-terminal-projection --test parity`). A change of the rule
  changes both. A pull request does not run that test (`cmux-next terminal suites` runs on the push to
  `feat-cmux-next`), so run it before the merge of a pin move.
- Conflict notes: `src/terminal/PageList.zig` (`resizeWithoutReflow` rows `.lt` and `.gt`, where `pull` is now a
  row count and not a flag; `frameBlankRowsBelow` and `frameRowsInHistory` before `trimTrailingBlankRows`), `src/terminal/Terminal.zig` (`resize`, `fullReset` keeps the flag), option 1029 in
  `src/terminal/c/terminal.zig` and `include/ghostty/vt/terminal.h`, `src/renderer/ReflowPreview.zig` (`snapshot`
  copies the flag), `src/termio/Manual.zig` and `src/termio/Termio.zig`.

### vt-1.0.1 and the cell background keys in one pin (ghostty-next, cmux #50150)

- Release branch `release/cmux-vt-1.0.1-cell-bg` at `5c01c7171`: a `--no-ff` merge of `release/cmux-gi-land-1-cell-guard`
  (`a84a1c7e4`, fork PR #93) into `release/cmux-vt-1.0.1` (`2bd5d2503`, fork PR #92). Clean merge, no conflicts. The
  pin is `5c01c7171`. GhosttyNextKit `xcframework-5c01c7171dc2c00d486f231adda7fb5bf6e55c97-apple-v6` (zip sha256 `ead90aeb...99c686c`, run 45296449754).
- Both entries below still describe what each side brings.

### Upstream libghostty-vt vt-1.0.1 merged into the pin (ghostty-next)

- Release branch `release/cmux-vt-1.0.1` at `2bd5d2503`: a merge of upstream tag `vt-1.0.1` (`108cacb17`, on
  ghostty-org/ghostty main, 2026-11-11) into `b37a94dfe`, plus three fixups (manaflow-ai/ghostty-next#92). It brings the
  209 upstream commits since the last sync `c7f68a7f4` (2026-11-03), `vt-1.0.0` and `vt-1.0.1` included. Base per
  `plans/cmux-next/ghostty-next.md` section 1; sync target per `skills/cmux-ghostty` (newest upstream `vt-*` tag).
  GhosttyNextKit `xcframework-2bd5d2503393243a2cf64b1cb21987f09d583477-apple-v6` (zip sha256 `b64cc772...efa546`, run 45009529949).
- C API: upstream's 1.0 ABI wins where it renamed or renumbered; the fork's additions stay (1024+ option and data
  values, Kitty replay, history digest, deferred prompt clear, deferred clipboard token). Renames cmux-tui's binding
  follows: `GhosttyTerminalCursorStyle` and the render state's cursor visual style are `GhosttyCursorStyle`
  (`GHOSTTY_CURSOR_STYLE_*`); `GHOSTTY_KITTY_IMAGE_DATA_*` are `GHOSTTY_KITTY_GRAPHICS_IMAGE_DATA_*` and the pixels
  are one `GhosttyString` (`..._PIXELS`); the formatter options struct is gone (`ghostty_formatter_set` per option,
  extras as `GHOSTTY_FORMATTER_EXTRA_*` bits); `*_setopt` are `*_set`; `GHOSTTY_SCROLL_VIEWPORT_*` are
  `GHOSTTY_TERMINAL_SCROLL_VIEWPORT_*`; `GhosttySelection`, `GhosttyGridRef`, `GhosttyStyle`,
  `GhosttyClipboardRead` and `GhosttyTerminalProgramStatus` have no `size` field; `GhosttyStyle` attributes are
  `flags` bits; `GHOSTTY_TERMINAL_OPT_*` 40-48 are renumbered (upstream added `CLIPBOARD_WRITE_MAX_BYTES = 40`).
- Prompt redraw on resize: upstream's design (prompt start tracked before the resize, `PageList.Resize.blank` keeps the
  prompt's row count on reflow) replaces the fork's cursor-up fix on the immediate path. The deferred clear
  (`prompt_redraw_waits_for_shell`) keeps its cursor-up in `Screen.clearPromptAtCursor`.
- Conflict notes: the merge commit's message lists each conflict and its resolution. The next sync merges the next
  `vt-*` tag the same way.

### Explicit cell backgrounds can show the window background (ghostty-next, cmux #50576)

- Release branch `release/cmux-gi-land-1-cell-guard` at `a84a1c7e4`: fork PR manaflow-ai/ghostty-next#93 on
  `b37a94dfe`. The pin is `a84a1c7e4`. GhosttyNextKit `xcframework-a84a1c7e4f95edf682920a0782ee914531fd2a15-apple-v6`
  (zip sha256 `12d5f79c...be46b`, run 45038230807).
- What: `background-cells-opacity` (an alpha for every explicit cell background) and
  `background-cells-neutral-fade` (an explicit background whose Oklab chroma differs from the theme background's by
  under 0.03 fades to clear by its lightness distance; 0 = off). Both unset keep the old rule. The alpha is
  `src/renderer/cell_bg_alpha.zig`, read in `generic.zig`'s `bg_alpha`. No C API change.
- Why: Leo, 2026-11-22: the Claude Code sent-message band "doesn't show my background! it's not transparent".

### A frame with no built cells draws the background only (ghostty-next, cmux f14)

- Release branch `release/cmux-gi-land-1-cell-guard` at `b37a94dfe`: `c370b103a` (`release/cmux-gi-land-1`) and the
  two commits of fork PR manaflow-ai/ghostty-next#91, red `c59eb2db0` (the seam and its tests) and fix `b37a94dfe`.
  No merge commit. The pin is `b37a94dfe`. GhosttyNextKit
  `xcframework-b37a94dfec401407047f34ecfbc5151be6566a56-apple-v6` (zip sha256 `d5085be1...814ed`, run 42836958007).
  Fork PR #91 itself merged into `release/cmux-gi-land-2` as `748966825`; cmux does not pin that line (cmux #40615
  reverted #40174).
- What: a renderer can draw a frame between its init and its first cell build (the macOS display pass and each
  synchronous draw). Until then `uniforms.grid_size` was `undefined` and the cell background buffer had its initial
  1 cell, and the cell shaders read `cells[grid_pos.y * grid_size.x + grid_pos.x]` with no bounds check. So a new
  surface could show memory that is not its own cells. `Contents.framePlan()` (`src/renderer/cell.zig`) is now the
  one source for both facts: `drawFrame` takes the grid from the cells that the frame uploads (0 x 0 before the
  first build), and a frame with no cells does not run the cell background pass or the cell text pass. It draws the
  background colour or image as before. `rebuildCells` no longer writes `uniforms.grid_size`. No switch.
- Why: cmux order f14 (a new split pane showed cells of another buffer and no prompt).
- Tests: three "Contents frame plan: " tests in `src/renderer/cell.zig`. They test the plan, not a GPU frame: the
  three lines in `drawFrame` that obey the plan are checked by reading.
- Files: `src/renderer/cell.zig`, `src/renderer/generic.zig`.
- Conflict notes: keep `uniforms.grid_size` with one writer (`drawFrame`, from `framePlan`) and keep both
  `if (cell_plan.cell_passes)` guards when upstream changes the frame's passes. Do not put the grid write back in
  `rebuildCells`. A bounds check in the shaders is not a replacement: the GLSL shaders use `uvec2`, where
  `grid_size.x - 1` wraps at a 0 x 0 grid.

### The embedder hears each frame the layer shows (ghostty-next)

- Release branch `release/cmux-gi-present-cb-1` at `a0e665d4f` (red tests `3e874ce8c` and `6ef7ba722`), on
  `b3a5ebfdf`. The pin is `c370b103a` on `release/cmux-gi-land-1`: the merge of `a0e665d4f` and `a0975fd8c` (the
  section below), with no conflict. ghostty-integration step 3 (P23).
- What: `ghostty_surface_set_present_callback(surface, cb, userdata)`. Each time a frame becomes the IOSurface layer's
  contents (off main after the GPU thread's own transaction commits; on main for a new size, the first frame, a display
  pass or an embedder present), `cb` gets `ghostty_surface_present_s`: the frame's pixel size, the reason
  (`GHOSTTY_PRESENT_CONTENT` at the shown size, `GHOSTTY_PRESENT_RESIZE` for another size or the first frame), the
  renderer's present sequence and `mach_absolute_time()`. Dropped and superseded frames are not reported. The layer
  reads the callback under the CA lock and calls it after the unlock, so the callback may take its own locks.
  `setSurfaceSync` now always takes the CA lock. The renderer's `prepareDeinit` removes the callback, so no frame is
  reported after `ghostty_surface_free` returns (the embedder may free the userdata then). cmux's
  `setContents:` swizzle (`TypingFrameProbe`) is deleted.
- Conflict notes: `include/ghostty.h` (after `ghostty_surface_host_frame_committed`), `src/apprt/structs.zig`
  (`PresentReason`, `Present`, `PresentCallback`), `src/apprt/embedded.zig`, `src/renderer/Metal.zig`,
  `src/renderer/metal/IOSurfaceLayer.zig` (every contents setter, `presentReportLocked`).

### Upstream scroll and resize fixes picked onto the pin (ghostty-next, GI PIN SYNC)

- Release branch `release/cmux-gi-pin-sync-2` at `a0975fd8c`, on `b3a5ebfdf`: first `9ae6954e2`, the upstream tests of
  the three resize fixes without their fixes (red), then `cherry-pick -x` of upstream ghostty-org/ghostty `5ce2325ec`,
  `1b8b3f55b`, `321a32a42`, `96d379822` and `15a443234`. All five picked with no conflict. The test parts of the three
  resize fixes fold into `9ae6954e2` (same bytes as upstream). The `endUpdate` fixes are byte-equal to upstream.
- What: `src/terminal/render.zig` `RenderState.endUpdate` looks up a row's styles once per segment and walks the
  pending runs as a shrinking slice (less work per row on every scroll frame). `src/terminal/PageList.zig` and
  `Screen.zig`: a resize that grows rows and shrinks columns keeps the scrollback it pulled down; a shrink with no
  scrollback clears the cursor pin's garbage flag (a Kitty image at the cursor drew nothing); the no-reflow column
  backfill remaps tracked pins when it stops early (a viewport pin was left on a freed page). No C API change.
- Why: plans/cmux-next/ghostty-integration.md step 2 (Lawrence m91).
- Not done here, on purpose: the full merge of upstream main. Upstream's libghostty-vt ABI freeze after the base
  (`657e82d1a`, `796f09a6f`, `12206bfb8`, `0b7f9c156`) replaces the formatter options struct with
  `ghostty_formatter_set/get` and renames 28 symbols that `cmux-tui/crates/ghostty-vt` calls (formatter, cursor
  style, Kitty image data, scroll viewport, encoder setopt). A merge with its conflicts resolved (not compiled) is
  `17b8ed38b` on `release/cmux-gi-pin-sync-1`; it needs the cmux-tui binding migration in the same pin PR.
- Conflict notes: the next upstream merge brings all five commits; they fold away (equal content).

### One pin for the RESIZE hold and the upstream picks (ghostty-next)

- Release branch `release/cmux-538a3e2e-resize-p0-22` at `b3a5ebfdf`: a `--no-ff` merge of
  `release/cmux-538a3e2e-upstream-picks` (`8379ecc8a`) into `release/cmux-538a3e2e-resize-p0-16` (`7a372c740`). Both
  branch from `538a3e2ef` (#86); the merge had no conflicts (the picks touch `render.zig` `RowBuilder.scan` and
  `ref_counted_set.zig`; the hold touches `Terminal.zig`, `Termio.zig`, `stream_handler.zig`, the renderer's host frame).
  The pin is this branch until #86, #87, #88, the P0 16 fix and #90 merge to fork `main`.

### A clear does not draw the grid (ghostty-next)

- Release branch `release/cmux-538a3e2e-resize-p0-16` at `7a372c740` (red test `b3cd3811c`, on `8e881185b`); the pin is
  that branch until it and #86, #87 and #88 merge to fork `main`.
- What: a full clear (ED 2, ED 0 from home) outside a synchronized update begins a picture and reaches only the last
  column. The picture reaches the last row when the program prints on it or moves there, or at a read's end when the
  grid's last two rows have text (`Terminal.programDrewBottomRows`). Other erases to the end reach both edges as before.
  ncurses programs (htop) write their repaint after the clear in several reads; the first read's end no longer marks
  the grid drawn.
- Conflict notes: `src/terminal/Terminal.zig` (`eraseDisplay`, `programOutputEnd`, `ProgramRedraw.cleared`).

### READY_PROGRAM means the program redrew the whole new grid (ghostty-next)

- Fork PR #88 (`resize-p0-13-ready`, head `8e881185b`, stacked on #87 `2db2ea423`); the pin is the release branch
  `release/cmux-538a3e2e-resize-p0-13` at `8e881185b` until #86, #87 and #88 merge to fork `main`.
- What: `Terminal.program_redraw` replaces `output_since_grid_change`. A picture begins at BSU (mode 2026), a CUP home
  (outside a synchronized update: when no picture is open, it went past the grid, or it scrolled), a full clear, or a
  line feed with no picture open (a scrolled picture). It is whole at ESU, or at the end of a PTY read outside a
  synchronized update, when it reached the last row and the last column (an erase to the end counts) and did not go
  past the grid (a CUP past the grid, a print past the last column, or a line feed that scrolls the whole screen).
  `drew_grid` then stamps `Target.program_fresh`, so `hostFrame(false)` returns `.ready_program` only for that frame.
- Conflict notes: `src/terminal/Terminal.zig` (`program_redraw`, `programIndex` from `index()`), `src/termio/Termio.zig`
  (end of read), `src/termio/stream_handler.zig` (BSU/ESU), `src/renderer/generic.zig`, `src/renderer/metal/Target.zig`.

### Host frames say whether the program drew at their grid (ghostty-next)

- Fork PR #87 (`resize-p0-12-hold`, head `2db2ea423`, stacked on #86 `538a3e2ef`); the pin is the release branch
  `release/cmux-538a3e2e-resize-p0-12` at `2db2ea423` until #86 and #87 merge to fork `main`.
- What: `Terminal.output_since_grid_change` (cleared by `Terminal.resize` when the grid changes, set by
  `Termio.processOutputLocked` on parsed output); `generic.zig` stamps `Target.program_fresh` for cells built from the
  live terminal at the frame's size after that output; `Metal.zig` `hostFrame(false)` returns `.ready_program` (C
  `GHOSTTY_HOST_FRAME_READY_PROGRAM = 7`) for such a kept frame and `.ready` for a frame of the size only. While the
  embedder presents host sizes, a program-fresh frame also goes through the main queue, so the embedder's pre-commit
  observer presents it in that refresh. cmux used it for the resize hold (`TerminalFramePresenter`, RESIZE P0 12)
  until 2026-12-07; since then no size waits for the program's redraw, and cmux presents such a frame as it does a
  `.ready` one.
- Conflict notes: touches `src/renderer/Metal.zig` next to #86's `hostFrameWaits`, `src/apprt/structs.zig` `HostFrame`
  and `include/ghostty.h` `ghostty_host_frame_e`.

### Upstream terminal performance picks: style-run scan and RefCountedSet dead-ID reuse (ghostty-next)

- Fork PR #90 (`lane/upstream-refcount-rowscan`, on `1740c4452`): `cherry-pick -m 1 -x` of upstream ghostty-org/ghostty
  #15111 (merge `171a4e044`, with its regression fix `d1ce0c465`) and #15121 (merge `b5d9c93da`). The pin is the release
  branch `release/cmux-538a3e2e-upstream-picks` at `8379ecc8a`: the same two picks on `538a3e2ef` (fork PR #86), so
  #86 stays in the pin until both merge to fork `main`.
- What: `src/terminal/render.zig` `RowBuilder.scan` finds a row's style runs in one pass; `src/terminal/ref_counted_set.zig`
  `add` reuses a dead item's ID in place once every ID was handed out, instead of returning `NeedsRehash` (which made
  every caller clone the whole page). Bench-only: `ghostty-bench +terminal-stream --scrollback-max-bytes` and a
  `ghostty-gen +hyperlink` generator.
- Why: Leo's dependency fork trawl (2026-11-07). `ghostty-bench`, 10 interleaved runs per binary, median ms:
  terminal-stream 120x80 links 122.5 -> 81.8 (1.50x), styled-heavy 80.8 -> 49.9 (1.62x); screen-clone styled-heavy
  render-locked 191.1 -> 147.6 (1.30x) at 120x80 and 135.9 -> 106.2 (1.28x) at 160x50. No row slower beyond noise.
- Review: fork PR #90 got a different-family SHIP at `8352952d0` and merged to fork `main` as `e23cc1c36`. The release
  branch commits are the same patches (`git patch-id --stable`: #15111 `e175f06dacd8` on `5083bc441` and `77fe41a73`,
  #15121 `5557340f3480` on `8352952d0` and `8379ecc8a`), and `git diff 8352952d0 8379ecc8a` is exactly #86's diff.
- Conflict notes: none; the next upstream sync brings both, so drop these picks then.

### An update draws at once while a host size's frame waits for the embedder's present (ghostty-next)

- Fork PR #86 (`fix/renderer-draws-now-for-a-waiting-host-frame`, head `538a3e2ef`, on `1740c4452`); the pin is the fix
  release branch `release/cmux-1740c445-resize-p0-10` at `538a3e2ef` until #86 merges to fork `main`.
- What: `src/renderer/Thread.zig` `drawsNow` gets `host_frame_waits` (`Metal.hostFrameWaits`: the embedder presents host
  sizes, a host size is set and its frame was not taken yet, `fresh.armed`). While it holds, every frame update draws at
  once instead of at the next display-link tick. A frame the renderer shows itself, off main, at the host size ends
  the wait (`fresh.shown_generation`), so at rest and in the renderer's own present mode output stays paced.
- Why: cmux RESIZE P0 10 (T render hop). In a key-resize spring the next refresh's size goes to Ghostty after each commit
  and draws at once; the program's redraw for the grid just sent was parsed ~3 ms later but waited for the next tick
  (the resize frame counted as drawn since the tick), raced cmux's present, and the next host size dropped it: the
  program's grid showed 2-4 refreshes behind its pane.
- Conflict notes: keep the `host_frame_waits` term in `drawsNow` when upstream changes the vsync pacing rule.

### A resize's prompt clear waits for the shell (ghostty-next, opt-in)

- Fork PR #85 (head `e6d6eec09`, on `850bb9849`), merged to fork `main` as `1740c4452`.
  GhosttyNextKit `xcframework-1740c44523895c3c0ec8f89203741abf3ca7efa3-apple-v6` (zip sha256 `ba1abb11...4ec426`, run 42336304101). New C API option
  `GHOSTTY_TERMINAL_OPT_PROMPT_REDRAW_WAITS_FOR_SHELL` (1028), `Terminal.flags.prompt_redraw_waits_for_shell`, default
  off. cmux-tui's `ghostty-vt` turns it on for every terminal (host and daemon mirrors); the app's surfaces turn it on in
  `src/termio/Manual.zig` (`Termio.swapTerminalLocked` keeps it on a terminal swap).
- What: a resize that would clear a redrawable prompt keeps it and stores `Terminal.prompt_redraw_pending` (the grid
  and prompt rows the shell drew at, from the first resize the shell has not answered). The stream handler's next
  action calls `Terminal.settlePromptRedraw`: the clear runs if the grid differs from the drawn grid (and marks the
  terminal dirty), else the prompt stays. A GHOSTSNP snapshot taken while a clear is pending carries it in the optional
  record PROMPT_REDRAW (tag 11, `src/terminal/snapshot/prompt_redraw.zig`, between CONTINUATION and READY), so a
  restored mirror clears at the same byte as the owner. Older decoders skip the record.
- Why: close-then-type P0 (empty fresh screen). zsh reads two SIGWINCHes of a 34 -> 35 -> 34 bounce as one, finds its
  old size and redraws nothing; the immediate clear left the prompt blank.
- Conflict notes: keep `settlePromptRedraw` first in `Handler.vt` and `Handler.vtPrintAscii` (both
  `stream_terminal.zig` and `termio/stream_handler.zig`), keep `.prompt_redraw = .false` for the primary screen's
  resize while the option is on, and keep record tag 11 free for PROMPT_REDRAW.

### The reflow preview re-wraps each frame's grid off the terminal lock (ghostty-next)

- Fork `main` at the merge commit `850bb9849` (fork PR #84, on `383b27d73`). #84 ports fork PR #83 (merged on
  `release/cmux-9ce9b7d0-e2` as `510ca45ff`); the source is byte-identical to #83's reviewed head `79d62f7c5`.
  GhosttyNextKit `xcframework-850bb98497044f6632310c303a68974b6289af4b-apple-v6` (zip sha256 `f8b0c657...3006f`, run 42047067774). No C API
  change: `ghostty_surface_set_reflow_preview` and `ghostty_surface_set_size` per frame, as before.
- What: the preview (`src/renderer/ReflowPreview.zig`) keeps the live terminal's last copy (`base`, not reflowed).
  A frame whose only change is the grid (each frame of a key resize or a divider drag) re-wraps a copy of `base`
  with no terminal lock held. The live terminal is copied under the lock only when it changed: a dirty flag, a
  color epoch, the watch's cursor (position, style, visibility, blink, password input) or colors (bg, fg, cursor),
  a new grid of the live terminal, or `base` lacking the history the new grid needs. The watch's dirty state is
  reset after it is read. A frame that draws the live terminal ends the preview.
- Why: cmux-ad m18 (T-REWRAP). Before, the watch's dirty state was never reset, so every preview frame copied the
  live terminal under the terminal lock (0.43-0.55 ms p50 at 200x60, M5 Max), against the output parser and the
  main thread's lock users. Now 1 copy serves 800 frames of a drag.
- Tests: `reflow preview:` in `src/renderer/ReflowPreview.zig` (6 tests, in the fork CI filter list); bench
  `ghostty-bench +reflow-preview` (ReleaseFast). Release line: reds 42018811302 and 42024684069, green 42025379357.
  Main (Zig 0.17): tests + bench 42040022802 (84/84; 1 copy for 800 frames), PR build 42040024043 (224/224, lib-vt
  481/481). Independent reviews: SHIP at `79d62f7c5` (#83), delta SHIP at `f9048ee65` (#84).
- Conflict notes: keep `self.watch.dirty = .false` right after the watch's `endUpdate` in `update`, and the
  `watchSnapshot` comparison around `beginUpdate`: without either, a frame either copies under the lock every time or
  draws a stale cursor. Keep `end()` in `source` when the live terminal is drawn.

### The embedder presents a new host size with its bounds (ghostty-next)

- Fork release branch `release/cmux-9ce9b7d0-e2` at the merge commit `12ec155e1` (fork PR #79, on `ae7c1f741` = fork
  PR #77 on `6cc749a8a` = fork PR #75 on `bd7ff2687` = fork PRs #72 and #73 on `7d43bb68b`, fork PR #71 on
  `635c6c12a` = fork PR #70 on `dfd07de4a`, the earlier pin `34e73ba8b` plus fork PR #69). GhosttyNextKit
  `xcframework-12ec155e1e67f8f33a1cee5fd2e129f59277465c-apple-v6` (zip sha256 `5defd8f8...30aa7`, run 41955494921).
- What: opt-in on macOS host-sized surfaces, `ghostty_surface_set_host_present(surface, GHOSTTY_HOST_PRESENT_EMBEDDER)`.
  The renderer still draws each new host size at once with cells rebuilt for it, but never shows a frame of another
  size than the shown one itself. A new size asks for no display pass, and a display pass never waits.
  `ghostty_surface_host_frame(surface, present)` answers NONE, HIDDEN, SHOWN, READY, PRESENTED, PENDING or HELD. With
  `present`, a READY frame becomes the layer's contents in the caller's Core Animation transaction, ordered by the
  present sequence. From the mode's start, and after the main thread changes the shown size, frames go through the
  main thread until `ghostty_surface_host_frame_committed`. An off-main present never commits while it holds the
  CA lock (fork PR #71: #70 committed under the lock and deadlocked against main's commit). A frame kept for the
  embedder's present that the layer cannot show in its bounds goes to no main-queue block (fork PR #75: it was
  dropped on main, one main wake per moving terminal and frame); the skip is decided under the CA lock and then
  the fresh-frame mutex, only while the kept frame is still that frame. An off-main present begins a CA
  transaction only for a frame it shows (fork PR #79: each frame that went through main, or that a newer frame
  superseded, committed an empty transaction on the GPU completion thread).
- Why: cmux FRAME OWNER REFACTOR stage S4 (ready-or-keep). In every commit a terminal's bounds and pixels change
  together, or both keep their last size. Before, a new-size frame landed in the old bounds 2-4 refreshes after the
  geometry. The waiting present (G1) cost main 4-9 ms per drag frame.
- Tests: `host present:` in `src/renderer/Metal.zig` and `src/renderer/metal/IOSurfaceLayer.zig` (real layer and
  IOSurfaces, no GPU) and the two `ghostty.h` enum parity tests. Four red/green pairs on the fork workflow, the
  last runs 41638046842 (red) and 41638050805 (green: 239/239, lib-vt 475/475). Four independent reviews; the
  last said SHIP at `9f88e48ee`.
- Open, not blocking (review 4): a mode switch can race a completion that read the mode without the lock (cmux sets
  the mode per surface and changes it only when the Debug switch changes).
- Fork PR #71 (the deadlock): with the switch on and the film recorder's load, main hung in
  `CA::Transaction::commit` and the Metal completion thread in `setSurfaceOffMain`, which committed while it held
  `[CATransaction lock]`. Since fork PR #79 an off-main present does lock, checks, then (only for a frame it shows)
  `begin`, set contents, unlock, `commit`; a frame that goes through main or that a newer frame superseded unlocks and
  commits nothing. `ghostty.h`: the
  embedder presents and sets the bounds in one explicit lock span (fork PR #72: not a layout or display pass), and
  never commits, flushes or draws in it (`ghostty_surface_draw`, a first frame's display pass). Test: `host present:
  an off-main present never commits while it holds the Core Animation lock` (red run 41694823112, green run
  41694827381; Codex SHIP at `3163f4b73`).
- Conflict notes: keep `setSurfaceOffMain` in the order lock, checks (`offMainDecisionLocked`), then `begin`, set
  contents, unlock, `commit` only for a frame it shows, in both modes: never commit under the lock, and never begin a
  transaction for a frame it does not show (fork PR #79, test `host present: an off-main present that does not show
  its frame commits no transaction`). Keep its gate check (`main_pending`) after the shown-size and sequence checks. Keep
  `changesShownSize` as the only condition that closes the gate in `setSurfaceCallback` and `setSurfaceSync`.
  `publishFresh` keeps the newest frame by present sequence.
- When cmux moves to fork `main`, port #70 to `main` (it is based on the release branch).

### A scroll region scroll breaks the soft wrap across its edges; the formatter carries blanks only across a joined wrap (ghostty-next)

- Fork release branch `release/cmux-9ce9b7d0-e2` (ghostty-next `34e73ba8b`): the pin `9ce9b7d08` plus only fork PRs #66
  (`fix-formatter-blank-carry`) and #68 (`fix-wrap-edge-history-cost`) and the release workflow change of fork PR #67. GhosttyNextKit
  `xcframework-34e73ba8ba7cb8da0115caeb780065e3a12f2f62-apple-v6`.
- Root fix (`771194607` red Zig tests, `3c717e511` fix): `cursorScrollRegionUp` (fast and slow paths),
  `cursorScrollAbove` with a bottom margin, `insertLines` and `deleteLines` with a full-width region move the rows
  inside the region and keep the rows outside it. The row above the region kept `wrap` and the row below it kept
  `wrap_continuation` while their neighbour inside was replaced. `Screen.breakWrapAbove` now clears both flags of the
  pair (and a spacer head) at each edge after the scroll. At a bottom margin the cursor row moves up with its `wrap`:
  a linefeed or SU first resets it (`cursorResetWrap`, red `e47ad0619`, fix `601585067`); printWrap's index keeps its
  wrap, which goes into the row the scroll makes. Left/right margin scrolls keep their old behavior.
- Scroll-path cost (red `bc393a54b`, fix `db6d27f78`): `breakWrapAbove` decides on the resident row first (its
  `wrap_continuation`, or for IL/DL the top row's flag read before the rows move) and reads a row in a compressed
  history page only when the pair was joined, so a region scroll never restores a history page for nothing.
- Cleared rows (red `221848c29`, fix `353151949`): `clearRows` (ED 0, 1 and 2, DECALN) resets the cleared rows and now
  breaks the soft wrap across both edges of the range, so a scrollback row no longer wraps into a cleared screen.
- Commit IDs in this section are those on `release/cmux-9ce9b7d0-e2`; the same changes on the fork PR branches
  have other IDs.
- Defense (`19ab1cbcb` red test, `406763ee6` fix): with `unwrap`, `PageFormatter` carried a row's trailing blank
  cells into a `wrap_continuation` row even after it had emitted a line break, so a stale flag moved that row right.
  Blank cells now reset when a line break goes out before the row (`broke_before`).
- Why: cmux VT fuzz finding E2. After DECSTBM 3;10 and a soft wrap at the region bottom, the attach replay drew the
  row under the region 43 or 163 columns to the right.
- Conflict notes: keep the `breakWrapAbove` calls after each scroll's row moves (not before; the flags move with the
  rows), and only for full-width regions. Keep `indexOpts(true)` in printWrap and `breakWrapAtBottomMargin` before the
  scroll in index and scrollUp. In the formatter, keep `broke_before` read before the pending blank rows
  are flushed (`blank_rows = 0`), and keep it in the `blank_cells = 0` condition next to `wrap_continuation`.
- When cmux moves to fork `main`, take #66 from `main` (after it merges there); this release branch is then obsolete.

### Offscreen embedded platform behind `-Dembedded-offscreen`

- Branch: `cmux-offscreen-platform`
  ([manaflow-ai/ghostty#252](https://github.com/manaflow-ai/ghostty/pull/252),
  merge `257a40956`), based on fork `main` at `dcb1d6965`.
- Commits: `26d3de457` (font query JSON builds on non-CoreText backends),
  `f6b196135` (offscreen platform), `d4f861aeb` (PIC static lib with the
  option), `fac3a25fa` (reject multi-plane dmabuf exports, close every fd),
  `d11eec801` (skip the frame when the offscreen context is not current),
  `30b183f6e` (validate the initial scale, check every C ABI field),
  `285c25641` (header docs: callback reentrancy, buffer reuse, EGL lifetime).
- What: `GHOSTTY_PLATFORM_OFFSCREEN = 6` with
  `ghostty_platform_offscreen_s { width, height, scale }` in
  `ghostty_platform_u` (the union stays 40 bytes, so
  `ghostty_surface_config_s` does not change). Ghostty owns one surfaceless
  EGL context per drawing thread and renders into its own framebuffer.
  `ghostty_surface_set_frame_callback` delivers an RGBA8 CPU readback
  (`ghostty_offscreen_frame_s`, rows bottom-up) and, on Linux,
  `ghostty_surface_set_dmabuf_callback` delivers a single-plane dmabuf
  (`ghostty_dmabuf_frame_s`, the callback owns the fd; a failed export falls
  back to the CPU readback). Offscreen surfaces draw on the app thread:
  `renderer/Thread.zig` asks `apprt.Surface.mustDrawFromAppThread` per
  surface, emits `GHOSTTY_ACTION_RENDER`, and the embedder calls
  `ghostty_surface_draw`, which delivers the frame before it returns. The
  path works with `GHOSTTY_SURFACE_IO_MANUAL_MIRROR` and never touches termio.
  Everything is behind the build option `-Dembedded-offscreen` (default
  `false`). Without it `Platform.Offscreen` is `void`, tag 6 fails with
  `UnsupportedPlatform`, no EGL code is analyzed and no EGL symbol is
  referenced. Metal rejects tag 6. The two setters are always exported, so the
  header and the library stay in sync.
- Why: the cross-platform GPUI client and the cmux-browser clients render
  daemon terminals offscreen on Linux and Windows and composite the frames
  themselves. One fork now serves them and the macOS app.
- macOS app: the default GhosttyKit build (`-Demit-xcframework=true
  -Dxcframework-target=universal -Doptimize=ReleaseFast`) is unchanged; PR 252
  reports the archive has no EGL references. cmux-next does not use tag 6 or
  the frame setters.
- Coverage: the PR's ABI tests (tag, struct layout, union size),
  `Platform.init` with and without the option, initial geometry and scale,
  app-thread drawing for offscreen surfaces only, callback registration.
  Linux and Windows runtime rendering was not verified in this fork.
- Artifact: https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-257a4095671cfe332082f4aad474f6789ced9ffc-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `03ae3a4e640191f7d15d1a72bd512f97e8f2e46a4d759aaa6c7b1e3a34a713f0`
  is pinned in `scripts/ghosttykit-checksums.txt`. Pinned by `feat-cmux-next`
  (previous pin there `b1a49b601`).
- Files touched (conflict surface for upstream merges): `include/ghostty.h`,
  `src/apprt/embedded.zig`, `src/build/Config.zig`,
  `src/build/GhosttyLib.zig`, `src/build_config.zig`, `src/renderer.zig`,
  `src/renderer/Metal.zig`, `src/renderer/OpenGL.zig`,
  `src/renderer/Thread.zig`, `src/renderer/opengl/EglContext.zig` (new).
- Conflict notes:
  - Keep tag 6. Tag 3 is the fork's embedder-owned `opengl` platform, and
    upstream may give its own offscreen work a different number.
  - If upstream changes the comptime `must_draw_from_app_thread` logic in
    `renderer/Thread.zig`, keep the per-surface check: macOS surfaces must
    still draw on the renderer thread.
  - Keep the union size at 40 bytes when adding platform members.
  - Known risk: the `opengl` and `offscreen` platforms must not mix on one
    thread in a process. Offscreen makes Ghostty's shared EGL context current
    on its drawing thread, while `opengl` expects the embedder's context to be
    current; mixing them draws with GL object names from the wrong context.

### PTY tee runs after the parser applies the bytes

- Commit: `8bfc3b026` ([manaflow-ai/ghostty#242](https://github.com/manaflow-ai/ghostty/pull/242)),
  directly on fork `main`.
- File: `src/termio/Termio.zig`
- What: `processOutput` calls the cmux PTY tee callback after
  `processOutputAndAdvanceLocked`, still under the renderer mutex. Before, it
  ran before the mutex was taken.
- Why: a tee consumer could drain bytes the grid did not reflect yet. cmux's
  predicted local echo reads the cursor under the renderer mutex and measures
  its offsets from it, so with the tee first it saw output whose cursor move
  had not happened. The existing consumers only enqueue (a buffered copy plus
  a wakeup) and never take the renderer mutex, so this cannot deadlock.
  cmux-next does not install a PTY tee.
- Conflict notes: keep the tee after the parser and inside the mutex. A tee
  callback must never take the renderer mutex.

### Fork main between `b1a49b601` and `dcb1d6965`

`feat-cmux-next` tracks fork `main` (coordinator decision, 2026-10-02). The pin
`257a40956` therefore also brings the fork-main merges that sat between the
previous pin `b1a49b601` and the #252 base `dcb1d6965`. Each change is
described in its own section; this list maps the merges:

- `8bfc3b026` #242: PTY tee after the parser (section above).
- `f807ab278` #243: Cloud VT replay keeps the active viewport anchored
  (section "Cloud VT replay keeps the active viewport anchored").
- `e30b48042` #245: OSC 133;A prompt starts its own logical line (section 15).
- `64cd5ebd4` #247: primary 133;P prompts and wrap padding (section 16).
- `c0b769c31` #246, `572de52b4` #248, `92d285495` #249: VT replay blank cells
  keep the default style (section "VT replay blank cells keep the default
  style"). #246 is the fix on `e1b8bf5f4`, #248 the same fix on `9961d09be`
  (`cd617fcf1` test, `e17043471` fix), #249 the same fix on `9d8d40319`.
  They touch `src/terminal/formatter.zig`; a conflict between them resolves to
  one copy of the style close before `splatByteAll(' ', blank_cells)`.
- `4330ffa33` #250: merges `9c1e67c07` (the #247 prompt wrap fix plus the
  #249 blank-cell fix) into fork `main`. No new code.
- `dcb1d6965` #251: config API returns window padding (section "Config API
  returns window padding"). Its fix commit `b1a49b601` was the previous pin.

The cmux `main` pin `324c02738` ("libghostty: expose local-only binding flag",
`GHOSTTY_BINDING_FLAGS_PREDICTION_LOCAL_ONLY`) is not on fork `main`, so this
pin does not have it. cmux-next does not use that flag.

### Config API returns window padding

- Branch: `cmux-config-get-window-padding` ([manaflow-ai/ghostty#251](https://github.com/manaflow-ai/ghostty/pull/251), merge `dcb1d6965`)
- Base: `9d8d40319` (`9961d09be` plus the styled blank row test fix)
- Commits: `a230c2b25` (failing test), `b1a49b601` (fix)
- Summary: `ghostty_config_get` returned false for `window-padding-x` and
  `window-padding-y` because `WindowPadding` is a non-packed struct without
  `cval`. `WindowPadding.C` and `cval` return `{top_left, bottom_right}` u32
  points; `ghostty.h` declares `ghostty_config_window_padding_s`. cmux-next
  reads it (`GhosttyRuntime.terminalPadding`) to put the terminal's first
  column on the pane grid under the tab icons.
- Coverage: the Ghostty test `c_get: window padding` (a step in
  `build-ghosttykit.yml`), cmux-next `PaneAlignmentTests`.
- Artifact: https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-b1a49b6015235d2b36a8473ff5ae72aa16db82b0-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `740cd227436bbb9d705158f87479dd58a07c6432715f0e708a7a8d88929443a9`
- Was pinned by `feat-cmux-next` (previous pin there `9961d09be`); the pin
  is now `257a40956`, which contains it through merge `dcb1d6965`.
- Conflict note: if upstream adds its own C value for `WindowPadding`, keep
  the field order `top_left`, `bottom_right`; cmux reads the header struct.

### Minimum contrast uses the host-painted background

- Branch: `cmux-min-contrast-host-bg`
  ([manaflow-ai/ghostty#269](https://github.com/manaflow-ai/ghostty/pull/269)),
  based on the cmux pin `a53c76d06`. Merge it with a merge commit so the pin
  stays reachable from fork `main`.
- Commit: `2b3fdc58e` (fix).
  Classic cmux pins the combined commit `cb1ef7091` (#270's `fca69640e`
  with this merged in, [manaflow-ai/ghostty#271](https://github.com/manaflow-ai/ghostty/pull/271));
  see the CSI 996 entry below.
- Summary: `macos-background-from-layer` and the macOS glass styles zero the
  background uniform's alpha, and the Metal `cell_text` vertex shader
  premultiplied it to black before running `minimum-contrast`. On a light
  theme, dark text failed the check against black and was drawn white on the
  light background cmux's host layer paints (#4156, #3967). `updateFrame` now
  sets a Metal-only `bools.host_paints_background` uniform where it zeroes the
  alpha, and the text shader treats `bg_color` as opaque for contrast and
  linear correction when it is set. The fill is still skipped.
- Coverage: `cmuxTests/GhosttyMinimumContrastLayerBackgroundTests` reads the
  presented IOSurface for Flexoki Light colors with `minimum-contrast = 2`.
- GhosttyKit: built by
  [run 38276408682](https://github.com/manaflow-ai/cmux/actions/runs/38276408682),
  archive SHA-256 `33af7242117297ed796c72c2f60c801e4b3bb12a703edd9cf9a34b84a9a2d4fc`.
  The combined pin's archive is listed under the CSI 996 entry.
- Conflict notes: the flag is set next to the glass and layer-background
  alpha zeroing in `updateFrame`; keep them together, and keep the Zig
  `Uniforms.bools` and the MSL `Uniforms` field order identical.

### CSI 996 reports the surface's runtime color scheme

- Branch: `cmux-csi996-runtime-scheme`
  ([manaflow-ai/ghostty#270](https://github.com/manaflow-ai/ghostty/pull/270)),
  based on the cmux pin `a53c76d06`. It carries only the termio commit of
  [manaflow-ai/ghostty#231](https://github.com/manaflow-ai/ghostty/pull/231).
- Commit: `fca69640e`. cmux pins the combined classic commit `cb1ef7091`
  ([manaflow-ai/ghostty#271](https://github.com/manaflow-ai/ghostty/pull/271),
  branch `cmux-classic-csi996-min-contrast`): `fca69640e` with #269's
  `2b3fdc58e` merged in. Merge #271 with a merge commit so the pin stays
  reachable from fork `main`.
- Summary: `CSI ? 996 n` and mode 2031 reports read a new `Termio.color_scheme`
  field instead of the parsed config's conditional state. `Surface.init` seeds
  it from the surface's conditional state and `colorSchemeCallback` updates it
  under the renderer mutex. Config reloads no longer touch it. Before, a config
  whose final `theme` is plain (cmux always resolves one) never put `.theme` in
  `_conditional_set`, so `changeConditionalState` kept the parser default and
  every dark surface answered light (manaflow-ai/cmux#14155).
- Coverage: `cmuxTests/GhosttyColorSchemeQueryTests` sends `CSI ? 996 n` to a
  real surface with a plain dark config. GhosttyKit `fca69640e` was built and
  published by
  [run 38302975941](https://github.com/manaflow-ai/cmux/actions/runs/38302975941)
  ([release](https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-fca69640ecf394f2ef9bd3ca77f2d18ef6f6d991-crashsubdir-cmux-crash-sentry-off-noi18n-v2)).
  The archive SHA-256 is `eb65ef0727344d8de11f95016c7b54cbe2902c01273271adc622be73561b20e6`.
  The combined pin `cb1ef7091` was built by
  [run 38322629210](https://github.com/manaflow-ai/cmux/actions/runs/38322629210)
  ([release](https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-cb1ef7091cdef0b581ee2cbd83742b653253523e-crashsubdir-cmux-crash-sentry-off-noi18n-v2)),
  archive SHA-256 `413515af9e3739068f91bae98bc33fa1d89d4ea20b35d0fa96b317379bb17ae2`;
  `GhosttyMinimumContrastLayerBackgroundTests` covers its min-contrast half.
- Conflict notes: `DerivedConfig` no longer has `conditional_state`; anything
  upstream that reads `self.config.conditional_state` in termio should read
  `self.color_scheme`. `termio.Options` gains a required `color_scheme` field.
  Independent of #269 (minimum contrast, same `a53c76d06` base). Fork `main`
  is far ahead of classic's pin, so never pin fork `main` for classic. If both
  land, branch from one fix commit, merge the other (they merge cleanly), merge
  that branch into fork `main` so it stays reachable, build GhosttyKit for it,
  and repin to that combined commit, keeping both checksum lines and both
  entries here.

### Link filter: the embedder vetoes hover regex links

- Branch: `link-filter`
  ([manaflow-ai/ghostty#267](https://github.com/manaflow-ai/ghostty/pull/267)),
  based on the cmux pin `7e880f6b6`.
- Commits: `210d333c9` (regression test and API), `a53c76d06` (fix).
- Summary: `ghostty_surface_set_link_filter(surface, cb, userdata)` lets the
  embedder reject a regex link before Ghostty underlines it, changes the
  pointer, reports mouse-over-link or opens it on click. The callback gets the
  matched text and runs on the renderer thread, or on the app thread with the
  terminal lock held, so it answers from what it already knows. OSC 8 links and
  `always` / `always_mods` highlights are not asked. cmux answers per surface
  so a Cmd-hovered path that names no file is not a link (cx-do47.1).
- Coverage: `resolveAtFiltered: the link a filter rejects is no link` runs in
  the `build-ghosttykit.yml` "Test Ghostty link filter" step. It failed on
  `210d333c9` in
  [run 38150926546](https://github.com/manaflow-ai/cmux/actions/runs/38150926546)
  and passed on `a53c76d06` in
  [run 38151479998](https://github.com/manaflow-ai/cmux/actions/runs/38151479998),
  which published
  [GhosttyKit a53c76d06](https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-a53c76d06b14c84b4ff5e159b02835ed167901e8-crashsubdir-cmux-crash-sentry-off-noi18n-v2).
  The archive SHA-256 is `e037a1579a0d3b507dce1d917b0822bdbd0a77c638a9f8fc82d97bc2fe200d5d`.
- Conflict notes: `link.resolveAt` keeps its signature and calls
  `resolveAtFiltered` with no filter; the renderer's hover path and
  `Surface.linkAtPos` pass the filter stored in the renderer state.

### OSC 7501 program status protocol

- Branch: `feat-osc7501-program-status`, based on cmux pin `76f5f8c7c`.
- Commits: upstream `bae2c3cdbf73f2ac33a67e4b0b7811165f0f62d4` was cherry-picked
  with `-x` as `abfda426093`; cmux-specific protocol forwarding and C ABI work
  follows through Ghostty `7e880f6b63e`.
- Summary: OSC 7501 queries echo the fixed query body and terminator, validated
  reports reach the full-app surface action path, prompt-start and RIS clear
  events are emitted, and Ghostty terminfo advertises `Pst`.
- Conflict notes: the upstream patch was based on a newer Ghostty tree. The
  fork kept its clipboard, APC, CJK, stream-handler, and action behavior while
  adding the parser, dispatch, callback, and ABI pieces. `kitty_metadata.zig`
  was restored as the shared parser helper required by the upstream parser.
- Coverage: upstream parser and stream-terminal behavior tests are present, with
  an added `build-ghosttykit.yml` filtered `program_status` lane. Hosted run
  [37878143382](https://github.com/manaflow-ai/cmux/actions/runs/37878143382)
  passed all tests and published
  [GhosttyKit 7e880f6b63e](https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-7e880f6b63ef63f3e3a1b7618e6e13283f155c61-crashsubdir-cmux-crash-sentry-off-noi18n-v2).
  The archive SHA-256 is `a06ac56041f5624c7f16b6a28a6ed552593aabc31d12f007e23fecf64690ba9b`.

### CJK fallback avoids repeated font collection scans

- Branch: `issue-18648-cjk-fallback-latency`, based on the cmux pin
  `17357e12a`.
- Commits: `cf8b9d396` (regression test), `fff35f432` (fix),
  `76f5f8c7c` (backend coverage guard).
- Summary: CoreText fallback used `CTFontCollection` discovery for Japanese
  kana and other CJK ranges. Every missing glyph could synchronously enumerate
  and score the installed fonts before the terminal rendered it. CJK fallback
  now uses CoreText's locale-aware `CTFontCreateForString` result directly;
  non-CJK fallback keeps the existing collection path.
- Coverage: `coretext CJK fallback keeps the direct codepoint result` failed on
  the pre-fix commit with `expected 1, found 39`, then passed in the local
  74-test Ghostty suite. The test now runs only for CoreText backends without
  FreeType, matching the direct lookup implementation. The existing CJK
  punctuation suite also passed. The hosted GhosttyKit build and its CJK,
  shaping, and compatibility lanes passed in
  [run 37850926294](https://github.com/manaflow-ai/cmux/actions/runs/37850926294);
  the hosted regression step passed in
  [run 37852501997](https://github.com/manaflow-ai/cmux/actions/runs/37852501997).
- Artifact: https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-76f5f8c7cc614d4f42cf67031cda488cbf8bae0f-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `b2d2528bb20da61bf882f0ba772ff6060cf29e821d5897af79c17bc1f9aee9e4`
  is pinned in `scripts/ghosttykit-checksums.txt`.
- The coverage-only `76f5f8c7c` follow-up leaves the ReleaseFast binary
  byte-identical to `fff35f432`; the exact-SHA release reuses that verified
  archive after the hosted build dispatch had no runner assignment.
- Conflict note: keep the CJK ranges on CoreText's direct fallback path so
  locale-sensitive selection and the deferred face loading behavior remain
  intact. Leave generic collection discovery available for other scripts.

### CJK punctuation keeps the resolver's font

- Branch: `fix-10733-cjk-punctuation-width`
  ([manaflow-ai/ghostty#265](https://github.com/manaflow-ai/ghostty/pull/265)),
  based on the current cmux pin `01f4e0fe2`.
- Commits: `b970b6677` (regression test), `17357e12a` (fix).
- Summary: the bidi run iterator no longer replaces a neutral character's
  resolved font with the preceding run's face. In `看——Ghostty` and `你……好`,
  the punctuation now uses its resolved narrow font instead of overflowing
  its one-cell slot with PingFang SC's full-width glyph. Explicit codepoint
  maps are also respected. itijah still owns bidi direction and visual order.
- Coverage: CoreText's `shape CJK punctuation preserves resolved fonts`
  exercises the reported strings, spacing/Latin/line-start controls, explicit
  fallback and codepoint maps, and cursor/selection boundaries. The
  `build-ghosttykit.yml` packaging lane runs it and the shaper regression suite.
  Test-only commit `b970b6677` failed with expected primary index 0, actual
  PingFang index 3 in [run 37702657286](https://github.com/manaflow-ai/cmux/actions/runs/37702657286).
  The fixed regression passed 74/74 tests and the native shaper suite
  passed 122/122 tests in
  [run 37702833993](https://github.com/manaflow-ai/cmux/actions/runs/37702833993).
- Artifact: https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-17357e12a0ac4a50841d8635ef593d4aaa6552c1-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `edc3f83d1c196310c4db643db5bc6a7e77b9a495a65361596776a84a988de7b0`
  is pinned in `scripts/ghosttykit-checksums.txt`.
- Conflict note: preserve resolver-selected fonts in both the visual boundary
  scan and the logical contents pass of `src/font/shaper/run.zig`. Do not
  reintroduce coverage-only neutral coalescing; a face containing a codepoint
  does not mean its glyph fits that codepoint's terminal cell width.

### Layer display after teardown no longer reaches the freed renderer

- Branch: `fix-metal-layer-display-cb-uaf`
  ([manaflow-ai/ghostty#258](https://github.com/manaflow-ai/ghostty/pull/258)),
  based on the previous pin `324c02738`.
- Commits: `4eb8a9c12` (regression test), `e2a26bc94` (fix)
- Summary: on macOS the host view keeps Ghostty's `IOSurfaceLayer` after
  `ghostty_surface_free`, and its `-display` still called `drawFrame` through
  `display_cb`/`display_ctx` on the freed renderer
  ([#17483](https://github.com/manaflow-ai/cmux/issues/17483)).
  `Metal.prepareDeinit` unbound them only on iOS. The macOS invalidation
  block, which already runs on main after the renderer thread joins, now
  clears both ivars, so `loopEnter` cannot rebind them. #17524 clears them
  from the cmux side as well.
- Coverage: Ghostty's `teardown invalidation makes display a no-op`, run by
  `build-ghosttykit.yml` before packaging. It passed in
  [run 37421168473](https://github.com/manaflow-ai/cmux/actions/runs/37421168473).
- Artifact: https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-e2a26bc9457c3a7c8bc3701c63676b41fc4cdf2c-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `bee3bce68bd6d5eb1496e17ebb0e4e3e4aea48e78a2f62dfe8fe7b8e9d512cd9`
  is pinned in `scripts/ghosttykit-checksums.txt`.
- Conflict note: upstream fixed the same bug in `4b4a5b241` by clearing the
  callback in `IOSurfaceLayer.release()` from the freeing thread. On a merge,
  keep the main-thread clear in `invalidateSurfaceUpdatesCallback`; taking
  upstream's `release()` clear as well is harmless on macOS but bypasses the
  iOS ownership check in `detachFromHostIfDisplayCallbackOwned`.

### VT replay blank cells keep the default style

- Branch: `fix-formatter-blank-cell-style-9d8d`
  ([manaflow-ai/ghostty#249](https://github.com/manaflow-ai/ghostty/pull/249)),
  based on `9d8d40319`. The same commits on top of `e1b8bf5f4` are
  [manaflow-ai/ghostty#246](https://github.com/manaflow-ai/ghostty/pull/246);
  cmux does not pin them because of
  [#16040](https://github.com/manaflow-ai/cmux/issues/16040).
- Commits: `1a3d3584c` (regression test), `559740279` (fix)
- Summary: the VT and HTML formatters wrote pending blank cells as spaces
  before switching to the next cell's style, so the spaces took the previous
  cell's colors. Claude Code's mascot sets a black background and skips three
  cells with CHA, which a Cloud replay painted as a black box. The formatter
  now closes a non-default style before the pending blanks.
- Coverage: Ghostty's `Page VT unstyled blank cells do not inherit the
  previous background`.
- Artifact: https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-55974027991e4230210712796cd87c7b3a2018ee-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `fadcca35636c45690dcfd180d0889f0adc3b0e636fadf7a97c74b14017031cf8`
  is pinned in `scripts/ghosttykit-checksums.txt`.
- Conflict note: upstream has the same bug. Keep the close before
  `splatByteAll(' ', blank_cells)`; it mirrors the row-break reset above it.

### Cloud VT replay keeps the active viewport anchored

- Branch: `issue-15109-replay-fix`
  ([manaflow-ai/ghostty#243](https://github.com/manaflow-ai/ghostty/pull/243))
- Base: fork `main` at `1beeee2b7`, which includes #241's
  `3429f20e9` trailing-row state fix.
- Commits: merge `e67359329` retains the exact startup-input bytes pair from
  #239 (`a78e21739`, `e168fd31c`); `9961d09be` preserves rows containing only
  background styling.
- Summary: a full-width background row is terminal content for VT and HTML
  formatting even when none of its cells contains text. Emitting that row
  keeps Cloud Codex's grey composer band aligned with the header, prompt, and
  status after replay. The #241 implementation remains the sole owner of the
  trailing-row delimiter state.
- Coverage: Ghostty's `Page VT preserves a fully styled blank row`, cmux-tui's
  `vt_replay_preserves_blank_tail_after_history`,
  `vt_replay_preserves_codex_composer_before_incremental_redraw`, and the
  cell-level Cloud replay tests.
- Artifact: https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-9961d09be3faf962b6e50541c3b709d5cd234472-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `f3d611f151e7337b116cd15e653d734bc04dd33d8bd5af5fd065bebb6ad78be9`
  is pinned in `scripts/ghosttykit-checksums.txt`.
- Conflict note: do not add another `blank_rows - 1` adjustment on top of
  #241. Its carried `TrailingState.rows = 1` is required for page boundaries;
  duplicating the subtraction under-emits a row and shifts the composer in
  the opposite direction. The styled-row classification is independent.

### Startup input keeps its bytes

- Branch: `issue-12915-hex-escape-bytes` ([manaflow-ai/ghostty#239](https://github.com/manaflow-ai/ghostty/pull/239))
- Commits: `a78e21739` (cherry-pick of upstream `29b82dd80c46`,
  ghostty-org/ghostty#13855), `e168fd31c` (round-trip test)
- Summary: the embedded apprt escapes `initial_input` with
  `std.zig.stringEscape`, which writes each non-ASCII byte as `\xNN`, and
  `config/string.zig` then encoded each `\xNN` as a UTF-8 codepoint. Text cmux
  typed as startup input, such as a `cmux workspace create --command` that
  prints a Korean OSC title, reached the shell as mojibake
  ([#12915](https://github.com/manaflow-ai/cmux/issues/12915)). `\xNN` is now
  one byte, as in Zig. A `text:` keybind with `\xNN` at or above `0x80` now
  sends that byte too; `\u{...}` still sends a codepoint.
- Coverage: the Ghostty tests `parse: hex escapes are bytes` and
  `cloneParsed restores Zig-escaped bytes`, run by `build-ghosttykit.yml`
  before packaging, and the cmux test `GhosttyStartupInputUTF8Tests`. Hosted
  [run 36360076795](https://github.com/manaflow-ai/cmux/actions/runs/36360076795)
  passed 75 tests with both filters at `e168fd31c` (one more than a single-test
  filter) and published GhosttyKit.
- Artifact:
  https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-e168fd31c0fc5893cdac933dc665307b3a760554-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `66d0089dcb7ea8873d86553e684e9b746d39c33318fa5c663a84e7fec68b098f`
  is pinned in `scripts/ghosttykit-checksums.txt`.
- Conflict note: upstream carries the same `string.zig` change, so a future
  upstream merge resolves it by taking either side. Keep the round-trip test
  in `config/io.zig`; it covers the embedded escape and parse pair together.

### Unfocused surface frame pacing

- Branch: `perf/unfocused-draw-cap` ([manaflow-ai/ghostty#234](https://github.com/manaflow-ai/ghostty/pull/234))
- Commit: `edefce778`
- Summary: unfocusing a surface stops its display link, so an unfocused
  surface used to render on every renderer wakeup. Its change-driven renders
  are now spaced at least 33 ms apart (about 30 FPS). A wake inside the
  interval keeps the terminal dirty and arms a one-shot timer whose render
  picks up every change made meanwhile. The focused surface and the vsync path
  are unaffected. This cuts WindowServer recompositing when several agents
  stream into background panes, which is most expensive on high refresh
  displays and behind glass or translucent windows.
- Coverage: the Ghostty `Thread` unit test
  `unfocused render pacer spaces unfocused frames`, run by
  `build-ghosttykit.yml` before packaging. Hosted
  [run 36248746801](https://github.com/manaflow-ai/cmux/actions/runs/36248746801)
  passed 74 tests with this filter at `edefce778` (the same count as the
  single-test CJK filter) and published GhosttyKit.
- Artifact:
  https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-edefce7785c9f439966c68588db1edbd6b435203-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `d77a7bdf50c78787c2649b314cd9ca8990af823510531ad547e26f3a978f472d`
  is pinned in `scripts/ghosttykit-checksums.txt`.
- Conflict note: the pacing check sits in `renderCallback` after the
  hidden/unrealized early return. The paced timer uses
  `unfocusedRenderTimerCallback`, which releases the pacer first so its own
  render is never deferred again; keep that ordering or a deferred frame can
  be lost until the next wakeup.

### CJK fallback ideograph sizing

- Branch: `issue-17490-cjk-fallback-sizing`
  ([manaflow-ai/ghostty#259](https://github.com/manaflow-ai/ghostty/pull/259))
- Commits: `4eabe98fc` (regression test), `b657a8188` (fix), `324f86c88`
  (keep the existing CI test filter), `5f0ae5e41` (exclude halfwidth Hangul),
  `01f4e0fe2` (exercise the capped mode directly)
- Summary: keep the existing measured ideograph width for fallback faces, but
  choose the target width by script. Hangul fallback faces use the primary
  font's full two-cell terminal span to avoid inter-character gaps. Chinese,
  Japanese, and other non-Hangul fallback faces retain the primary font's
  height-capped estimate, so their glyphs stay balanced with Latin text.
- Coverage: the Ghostty `Collection` regression test
  `ideograph fallback sizing fills two primary cells` plus
  `ideograph fallback sizing keeps the primary ASCII height by default`.
  The test-only commit fails with `expected 1.25, found 1.75`; the fixed head
  passes 75 tests locally. Hosted [run 37566676819](https://github.com/manaflow-ai/cmux/actions/runs/37566676819)
  passed the Ghostty filters and published GhosttyKit.
- Artifact: https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-01f4e0fe2d8c492a5b61d0e316c3086d644ca8aa-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `6bae252ae9ec57b5135dc58f8c78dbaeaf01611c3c3e18e75b6e1993dffab5ec`
  is pinned in `scripts/ghosttykit-checksums.txt`.
- Conflict note: preserve the distinction between `icWidth()` for the
  height-capped Chinese/Japanese target and `fallbackIcWidth()` for the
  Hangul fallback target. Fallback entries retain their adjustment so a face
  shared by both scripts is loaded with the appropriate scale for each.

### Cloud restore replay trailing rows

- Commit: `a3e9304c5d19c8667f58a342830f774579c74472`
- Summary: preserve trailing physical blank rows until the VT cursor/state
  restoration footer when replay requests cursor restoration. Normal formatter
  output and soft-wrap behavior are unchanged.
- Verification: hosted Ghostty test workflow passed before the GhosttyKit build;
  the cmux replay regression is `vt_replay_preserves_blank_tail_after_history`.
- Artifact:
  https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-a3e9304c5d19c8667f58a342830f774579c74472-crashsubdir-cmux-crash-sentry-off-noi18n-v2
- SHA-256 `98697b9a49b36e835e900f716ac054cf2476d97bf40ea2742454e735ac5aa3a9`
  is pinned in `scripts/ghosttykit-checksums.txt`.

The submodule pinned by this branch is `17357e12a`, the punctuation font
selection fix on top of `01f4e0fe2`. The previous pin `01f4e0fe2` is the
script-aware CJK fallback sizing fix on top of `e2a26bc94` (the layer display teardown fix,
manaflow-ai/ghostty#258). Artifact
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-01f4e0fe2d8c492a5b61d0e316c3086d644ca8aa-crashsubdir-cmux-crash-sentry-off-noi18n-v2
has SHA-256 `6bae252ae9ec57b5135dc58f8c78dbaeaf01611c3c3e18e75b6e1993dffab5ec`, pinned in
`scripts/ghosttykit-checksums.txt`.
The previous pin `e2a26bc94` is the layer display teardown fix
([manaflow-ai/ghostty#258](https://github.com/manaflow-ai/ghostty/pull/258)) on
top of `9c1e67c07`, the merge of `c318e7825` (the 133;P prompt and wrap padding
fix, section 16, manaflow-ai/ghostty#247) and `559740279` (the VT replay
blank-cell style fix, manaflow-ai/ghostty#249), landed on fork main by
manaflow-ai/ghostty#250. It carries `e1b8bf5f4` again; see
[#16040](https://github.com/manaflow-ai/cmux/issues/16040). Artifact
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-e2a26bc9457c3a7c8bc3701c63676b41fc4cdf2c-crashsubdir-cmux-crash-sentry-off-noi18n-v2
has SHA-256 `bee3bce68bd6d5eb1496e17ebb0e4e3e4aea48e78a2f62dfe8fe7b8e9d512cd9`, pinned in
`scripts/ghosttykit-checksums.txt`.
Earlier: the submodule pinned by this branch is `559740279`, the VT replay blank-cell
style fix (manaflow-ai/ghostty#249) on top of `9d8d40319`, which is `9961d09be`
plus its styled blank row test fix. It leaves out `e1b8bf5f4`: with it, cmux
DEV.app does not open its socket on current main
([#16040](https://github.com/manaflow-ai/cmux/issues/16040)). Artifact
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-55974027991e4230210712796cd87c7b3a2018ee-crashsubdir-cmux-crash-sentry-off-noi18n-v2
has SHA-256 `fadcca35636c45690dcfd180d0889f0adc3b0e636fadf7a97c74b14017031cf8`,
pinned in `scripts/ghosttykit-checksums.txt`. The previous pin was `9961d09be`
(set by #15747); the pin before that was `e1b8bf5f4`,
the OSC 133;A prompt line fix (section 15, manaflow-ai/ghostty#245) on top of
`9d8d40319`, which corrects the styled blank row test (artifact SHA-256
`d18c7ddcc9f503cf2b03dff07b7001f4fc04f60d3d22bf84b2b4d5d5ce9ec885`). The pin
before that was `9961d09be`,
the Cloud VT replay
styled-blank-row fix on top of fork `main`, Ghostty #241's carried trailing
row state, and the exact #239 startup-input commits. The previous pin was
`e168fd31c0`, the startup-input bytes change on top of `edefce7785`. The
previous pin was `edefce7785`, the unfocused surface
frame pacing change on top of `0068ece733`. The previous pin was
`0068ece733`, the CJK fallback sizing fix
on top of `a3e9304c5d`. It keeps a primary face without an ideograph metric at
the full two-cell terminal span, so Hangul glyphs selected through CoreText
fallback do not leave a gap before the next terminal cell. The previous pin
`a3e9304c5d` is a cmux-only replay fix on top of `c5c31ce819`, the upstream
Ghostty merge commit for PR #218 after the embedded-environment lifetime fix
from PR #227 was merged. That replay fix preserves physical blank rows until
cursor/state restoration completes, so a restored Cloud grid cannot regain
stale history rows. The base SHA preserves cmux's Cloud loopback link-detection
changes while adding the localhost-port punctuation fix and owned POSIX
environment snapshots for embedded hosts.

The pin before `a3e9304c5d` was `35ae29b7c2`, the merge of fork `main` at
`3869e81a0` into the Cloud loopback link-detection branch (`46428d790`, bare localhost port links,
`59112c1aa` its test). Fork `main` at that point carried, on top of cmux's
previous pin `4a0e9e185` (cmux #12842): the NFD Hangul shaping fix (fork PR
#221, merged as `3869e81a0`; its branch tip `370f08cf1` is `4a0e9e185` merged
into the Hangul commits), the targeted upstream picks of fork PR #224 (input
encoding, erase/scroll state, termio lifetime), the write-pool FIFO fix of fork
PR #223, and the `clear_screen` scrollback change of fork PR #213. It
includes the incremental embedded configuration propagation and Fish SSH
feature-gating fixes described below, plus the renderer/API compatibility pin
and the repeated word-selection drag anchor fix. Its tree includes the prior
fork changes below, including tokened iOS render dispositions, VT formatter
cursor restoration, VT stream-boundary visibility, and Hangul canonical font
resolution.

### Base feature pin

- Branch:
  - https://github.com/manaflow-ai/ghostty/tree/main (contains the Hangul fix
    through merge commit `3869e81a0`; the pin itself is one merge ahead of
    fork `main`, on the Cloud loopback link-detection branch)
- Commit:
  - `c5c31ce819` (upstream merge of Ghostty #218 after #227; preserves Cloud
    loopback behavior and is reachable from `manaflow-ai/ghostty:main`; the
    current branch adds `a3e9304c5d` above it)
- Summary:
  - Fixes localhost-port sentence punctuation and owns POSIX environment
    snapshots retained by embedded Ghostty, on top of the
    the NFD Hangul shaping fix and jamo/style coverage, the fork PR #224
    upstream picks, the write-pool FIFO fix, `clear_screen` scrollback erasure
    and bare localhost port-link detection on top of cmux's prior pin,
    preserving incremental embedded configuration propagation and Fish SSH
    feature gating, with the renderer/API compatibility pin and repeated
    word-selection drag anchor behavior.
- Verification:
  - `src/font` at `35ae29b7c2` is byte-identical to `370f08cf1`
    (`git diff 370f08cf1 35ae29b7c2 -- src/font` is empty), so the Hangul
    results below apply to this pin's font code unchanged.
  - Zig 0.16.0 on macOS 26.4, at `370f08cf1`, `-Dtest-filter=Hangul`: 78/78
    with the CoreText shaper and 77/77 with `-Dfont-backend=coretext_harfbuzz`.
    73 of those run regardless of the filter under either backend (a filter
    matching nothing still reports 73), so the filter itself selects 5 tests
    with CoreText and 4 with HarfBuzz; `-Dtest-filter=composedSyllable` adds
    the 3 `hangul.zig` unit tests.
  - At `6f2701078`, reverting only `src/font/shaper/run.zig` to the test-first
    commit turns 3 of them red under both shapers: CoreText `expected 218,
    found 1942` (the Apple SD Gothic Neo glyph ID from the report), HarfBuzz
    `expected 218, found 0` (`.notdef`). The inherited fork CI skips tests
    outside ghostty-org, so these were run by hand on a leased fleet Mac.
  - A tagged cmux app built against the `370f08cf1` GhosttyKit renders both
    configurations from cmux #12753 correctly where the earlier pins drew
    unrelated symbols (cmux #12826). The `35ae29b7c2` archive itself was not
    run through that check.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-35ae29b7c2bcee7c721d515d0096a9bc3f3242bb-crashsubdir-cmux-crash-sentry-off-noi18n-v2
  - SHA-256 `6f83f20842140a782c8029156aabe92c246a181682794f01ad0a30ca43c76620`
    is pinned in `scripts/ghosttykit-checksums.txt` (cmux #12669).
  - The Hangul branch tip `370f08cf1` also has a published archive,
    https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-370f08cf15a6ab646b9a291f72af034bb0960fb3-crashsubdir-cmux-crash-sentry-off-noi18n-v2
    (SHA-256 `ec53b8992b466ecd9cc87b42754188fe504898ff0b139f54b3eef1dc6a441233`,
    `build-ghosttykit.yml` run 35197286294, embeds `1.3.2-HEAD-+370f08c`). Its
    checksum stays in `scripts/ghosttykit-checksums.txt` because that is the
    build the runtime proof used.

### Fish SSH feature gating

- Branch:
  - https://github.com/manaflow-ai/ghostty/tree/issue-10557-reload-config-stall
- Commit:
  - `fd13a3fc2` (shell-integration: fix Fish SSH feature condition)
- File:
  - `src/shell-integration/fish/vendor_conf.d/ghostty-shell-integration.fish`
- Summary:
  - Groups the `ssh-env` and `ssh-terminfo` alternatives beneath the shared
    `GHOSTTY_BIN` guard instead of chaining `and`/`or` commands whose final
    `and` made the `ssh-env`-only case depend on `ssh-terminfo`.
  - Preserves the existing per-feature forwarding flags and installs the Fish
    `ssh` wrapper when either feature is enabled.
- Conflict note:
  - If upstream rewrites Fish SSH integration, retain behavior coverage for
    `ssh-env`, `ssh-terminfo`, and the combined feature set.
- Verification:
  - `tests/test_issue_8093_ghostty_ssh_binary_path.py` with Fish 4.6.0.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-fd13a3fc20f8aab4136437b5693e2e447b86eafc-crashsubdir-cmux-crash-sentry-off-v1
  - Historical artifact SHA-256: `4b0ad8668eb50b57a36868c693ab80d5a75e9b0c4900e97f8f95150e0c7d9a35`
    (not retained in the current `scripts/ghosttykit-checksums.txt` manifest).

### Incremental embedded configuration propagation

- Branch:
  - https://github.com/manaflow-ai/ghostty/tree/issue-10557-reload-config-stall
- Commit:
  - `64b5767a6` (embedded: allow app-only config updates)
- Files:
  - `include/ghostty.h`
  - `src/App.zig`
  - `src/apprt/embedded.zig`
- Summary:
  - Adds `ghostty_app_update_config_without_surface_propagation`, which applies
    conditional app state and emits the app-scoped config-change action without
    walking the native surface registry.
  - Keeps `ghostty_app_update_config` behavior unchanged by factoring its
    existing surface and app phases into separate internal methods.
  - Lets cmux prioritize visible surfaces and spread offscreen derivation across
    main-actor turns while sharing one finalized configuration pointer.
- Conflict note:
  - If upstream splits app configuration from surface propagation, replace this
    fork API with the upstream seam. Until then, keep the legacy full-update API
    propagating to surfaces and keep the app-only API explicitly host-managed.
- Verification:
  - Universal ReleaseFast GhosttyKit build with native Sentry disabled.
  - Exported symbol verified in macOS universal, iOS device, and iOS simulator
    archives.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-64b5767a64acac59dad75d9de606e2e06d118e3e-crashsubdir-cmux-crash-sentry-off-v1
  - Historical artifact SHA-256: `88d0c1af6eaed2db05f327c935ad9c4da4d5cf46b8404f8fd2e14b939a258359`
    (not retained in the current `scripts/ghosttykit-checksums.txt` manifest).

### Repeated word-selection drag anchor

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/211
- Commits:
  - `aa2fb7d9e` (test: anchor repeated selection at second click)
  - `fb90d3515` (fix: anchor repeated word selection at latest click)
  - `3f33233aa` (docs: describe repeated selection anchor)
- File:
  - `src/terminal/SelectionGesture.zig`
- Summary:
  - Moves the tracked pin and surface coordinates to every accepted repeated
    press, so a double-click drag starts at the word under the second click.
  - Measures the next repeat distance from the preceding press, matching the
    moving anchor and preserving chained double/triple clicks.
  - Adds behavior tests for the moved double-click anchor and chained repeat
    distance.
- Conflict note:
  - Preserve the latest-press anchor when integrating upstream selection
    changes. A repeat that selects the new word but drags from an older pin
    regresses the visible selection and the next repeat's distance check.

The corresponding universal ReleaseFast GhosttyKit archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-abd40f6e472d57f2d4bb182004bb5f3fac8df961-crashsubdir-cmux-crash-sentry-off-noi18n-v2
with SHA-256 `fdb0f7e844fa086a410f0b1df23badf2b0503c084e1c66c297e22930758b6971`
pinned in `scripts/ghosttykit-checksums.txt`.

### iOS tokened render disposition and nonblocking prompt reveal

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/200
- Commits:
  - `6b221bd26` (ios: report tokened render dispositions)
  - `e96f2fa1a` (refactor: simplify render failure callback)
  - `531e49bd6` (ios: make prompt scroll nonblocking)
  - `d13061b27` (test: cover terminal render delivery gaps)
  - `3da10da73` (fix: guarantee tokened render disposition)
- Files:
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/renderer.zig`
  - `src/renderer/Thread.zig`
  - `src/renderer/generic.zig`
  - `src/renderer/metal/Frame.zig`
  - `src/renderer/metal/IOSurfaceLayer.zig`
  - `src/renderer/opengl/Frame.zig`
  - `src/termio/Termio.zig`
- Summary:
  - Pairs the existing exact-frame presentation callback with discarded and
    backend-failed outcomes, including layer-size and surface-generation
    rejection after GPU completion.
  - Rejects asynchronous tokened requests on iOS, where external-drain mode
    does not service the renderer-thread request slot, and terminally fails a
    request accepted across another platform's drain-mode transition.
  - Releases delivery gates even when a host omits the optional failure
    callback, while preserving explicitly null callback userdata.
  - Adds a try-only scroll-to-bottom operation so iOS prompt reveal retries on
    its display driver instead of blocking the output queue on Ghostty state.
- Conflict note:
  - Preserve one terminal disposition for every accepted token. If upstream
    changes Metal layer assignment or external-drain ownership, keep iOS
    submissions on the external driver and retain the post-GPU discard signal.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-3da10da73ae848c0310e3e0f0cb29e509c2f6963-crashsubdir-cmux-crash-sentry-off-v1
  - SHA-256 `6a02a2ec3794de79a02af993083292a89517d2533eb20c746deca377f23456bd`
    is pinned in `scripts/ghosttykit-checksums.txt`.

### VT formatter cursor restoration after margins

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/191
- Commit: `533c27ae1` (Preserve saved cursors during formatter replay)
- File: `src/terminal/formatter.zig`
- Summary:
  - Restores the active cursor after terminal-wide state during VT formatter
    replay and derives CUP coordinates from the emitted margins and origin mode.
  - Preserves application-owned saved cursors instead of using DECSC/DECRC as
    replay scratch state.
  - Fixes the formatter replay mismatch reported by the cmux Valgrind tests.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-f76c132e526f124fe4aaebd39f516751656844bc-crashsubdir-cmux-crash-sentry-off-v1
  - The hosted build published the 129,284,050-byte archive and verified SHA-256
    `af9f8f12e6f41ffe00b5b65f150bb887b19dc752e47d20d3c351696c803509af`,
    which is pinned in `scripts/ghosttykit-checksums.txt`.

### Hangul shaping uses the resolved spelling

- Issue: https://github.com/manaflow-ai/cmux/issues/12753
- Commits:
  - `452bc460c` (test: reproduce NFD Hangul fallback glyph mismatch)
  - `3a7fc9230` (fix: shape NFD Hangul with the resolved syllable)
  - `e5a6849dc` (test: cover Hangul jamo fonts and style fallback)
  - `6f2701078` (test: cover Hangul selection bounds, copy path, and uncomposable jamo)
  - `370f08cf1` (merge of cmux `main`'s pin `4a0e9e185`; touches only
    `src/termio` and `src/datastruct`, no overlap with `src/font`)
  - Reached cmux `main` through the `35ae29b7c2` pin (cmux #12669), which
    contains the fork `main` merge `3869e81a0` of PR #221; `src/font` there
    is identical to `370f08cf1`.
- `RunIterator.resolveFontInfo` carries the canonical syllable together with
  its resolved font index. Both CoreText and HarfBuzz receive that spelling,
  preventing CoreText from returning jamo fallback glyph IDs that would be
  rasterized with the selected, composed-only face.
- Composition is limited to the existing modern L+V, L+V+T and LV+T cases
  whose composed syllable resolves. Uncomposable clusters and per-jamo fallback
  retain their existing path. Stored terminal cells and copy bytes are unchanged.
- The regression uses a licensed, renamed D2Coding subset without jamo glyphs.
  A similarly licensed Source Han Mono subset with direct jamo coverage exercises
  the jamo-capable and regular-style fallback cases.
  It checks glyph IDs, column positions, regular/bold styles, cursor and
  selection run breaks (including a selection bound on a wide syllable's spacer
  tail), preserved NFD storage, and the copied line through `selectLine` +
  `selectionString`. An archaic-vowel cluster, which has no precomposed
  syllable, must keep the per-jamo path and shape to the selected face's own
  replacement glyph. Before the fix CoreText returns glyph 1942 where the
  selected fixture face requires 218, and HarfBuzz returns `.notdef`.
- Why this lives in the run iterator: the CoreText shaper consumes the glyph
  IDs of every `CTRun` without checking which font CoreText used, so any
  codepoint the run's face lacks comes back as a substituted font's glyph ID
  and is drawn with the wrong face. The run iterator is what guarantees every
  codepoint it hands over is covered by the run's face; #185 broke that for
  composable Hangul and this restores it. Hardening the shaper itself to reject
  substituted runs is deliberately not part of this change: a false positive
  would turn correct text into tofu for every font, which needs its own
  validation.
- Conflict note: preserve the face/codepoint pairing if upstream restructures
  run construction. Resolver-index equality alone does not detect this bug;
  keep `src/font/shaper/hangul_test.zig` exercising actual shaping.

### Hangul NFC/NFD canonical font resolution

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/185
- Commits:
  - `0316a8de8` (test: NFC and NFD Hangul must resolve the same font face)
  - `3fbdd078d` (font: resolve NFD Hangul clusters via canonical composition)
- Files:
  - `src/font/hangul.zig` (new)
  - `src/font/main.zig`
  - `src/font/shaper/run.zig`
  - `src/font/shaper/coretext.zig` (test)
- Summary:
  - Font selection keyed on the raw stored codepoints of a grapheme cluster,
    so a decomposed Hangul cluster queried the resolver with its leading jamo
    while the equivalent precomposed syllable queried with the syllable
    codepoint, selecting different fallback faces (and bypassing
    `font-codepoint-map` entries for U+AC00-U+D7A3) for canonically
    equivalent text.
  - `src/font/hangul.zig` implements the algorithmic Hangul canonical
    composition from The Unicode Standard ch. 3.12 (L+V, L+V+T, and LV+T
    clusters over the modern jamo ranges). `RunIterator.resolveFontInfo`
    resolves the face through the composed codepoint first, so both
    encodings produce the identical resolver query.
  - Terminal cell contents are unchanged: copy/paste returns the original NFD
    codepoints. The follow-up above also composes shaping input; relying on
    CoreText to compose after selecting a composed-only face caused #12753.
- Conflict note:
  - Upstream tracks the same defect in
    https://github.com/ghostty-org/ghostty/discussions/4163. If upstream
    lands its own cluster-level or normalization-based resolution, prefer
    the upstream mechanism and drop `src/font/hangul.zig` plus the
    `resolveFontInfo` hook, keeping the resolver and shaping regression tests to prove
    the behavior survives the merge.
- Fixes:
  - https://github.com/manaflow-ai/cmux/issues/9583
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-3fbdd078dfc499134710d3cf9ce2c5e06fa101aa-crashsubdir-cmux-crash-sentry-off-v1
  - SHA-256 `e8ce9217b32486f8070600b673d9a25e7270dcca9f5565781684f92ffb2f7eb5`
    is pinned in `scripts/ghosttykit-checksums.txt`.

### VT stream-boundary visibility

- Commit: `11aa609d7` (Expose safe VT stream snapshot boundary), reapplied
  on fork main as `9513174f2`
- Files: `include/ghostty/vt/terminal.h`, `src/terminal/c/terminal.zig`,
  `src/lib_vt.zig`
- Summary:
  - Exposes a read-only libghostty query that reports whether the VT stream
    parser has no incomplete escape sequence buffered.
  - Lets cmux cut a distributed terminal snapshot only at a replay-safe byte
    boundary, while retaining later raw PTY bytes for each smart client.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-11aa609d75dec882ef2f83171e2cbe887aeddbc5-crashsubdir-cmux-crash-sentry-off-v1
  - SHA-256 `1a4acbcc9e0e5b20c0b4dad6660d0c08546a5d36192053834df960144fa8fdb9`
    is pinned in `scripts/ghosttykit-checksums.txt`.

The renderer line was reviewed in
https://github.com/manaflow-ai/ghostty/pull/168, following the merged
https://github.com/manaflow-ai/ghostty/pull/153,
https://github.com/manaflow-ai/ghostty/pull/165, and
https://github.com/manaflow-ai/ghostty/pull/166,
https://github.com/manaflow-ai/ghostty/pull/167, then integrated by
https://github.com/manaflow-ai/ghostty/pull/169. The combined head adds
lossless hidden-tab renderer reclamation, forced renderer rebuild
transactions, shared custom Metal pipelines, compile-attempt-owned failure
backoff, one observation owner per native tab group, and bounded app-mailbox
turns. Retry timers validate lifecycle generations immediately before xev
reset, so a stale cross-thread handoff cannot replace a fresh 250 ms deadline.
The seven PRs landed in merge commits `1e86b46e2`, `4dab6fd6c`,
`2fc66ed15`, `3c1b75d25`, `c467d389c`, `64d7fca66`, and `4d6f0014f`.
The final font integration landed in merge commits `23003282d` and
`36a46414a`.

### Cached macOS unified loggers

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/177
- Commits:
  - `a019bcab2` (test: skip formatting for disabled macOS logs)
  - `ee691e86b` (fix: cache and gate macOS loggers)
- Files:
  - `pkg/macos/os.zig`
  - `pkg/macos/os/log.zig`
  - `src/main_ghostty.zig`
- Summary:
  - Gives each compile-time Ghostty log scope one lazily initialized,
    process-lifetime `os_log_t` through `dispatch_once_f`, replacing per-event
    `os_log_create` and `os_release` calls.
  - Checks `os_log_type_enabled` before allocating or formatting at the shared
    `Log.log` boundary, so disabled types cannot pay the enabled-path setup
    cost.
  - Adds an always-disabled-log formatting probe and a counter-backed cache
    initialization test. The first commit intentionally fails the probe before
    the production fix.
  - In a ReleaseFast workload targeting 25 million disabled events over five
    seconds, median normalized CPU fell from 0.904 core to 0.123 core; median
    CPU seconds per million events fell from 0.2072 to 0.0248.
  - Conflict note: keep logger identity scoped by compile-time subsystem and
    category, keep initialization thread-safe and process-lifetime, and keep
    the type-enablement check before every message allocation or formatter.

The cached-logger integration at `754c95d4f` has a universal ReleaseFast
GhosttyKit archive built with Zig 0.16.0 by
https://github.com/manaflow-ai/cmux/actions/runs/31135442829. It is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-754c95d4f286ff7a0cebbc5d5b198818ebf80cf1-crashsubdir-cmux-crash-sentry-off-v1
and its SHA-256 is pinned in `scripts/ghosttykit-checksums.txt`. The published
asset was downloaded again, passed `scripts/validate-xcframework-archive.py`,
and matched SHA-256
`cd86cb5fbb7087021383999fe4ca920b0af616ba7d71b05aa7f41a58a9f7a54b`.

### iOS startup locale before crash reporting

- Commit: `f0f8273b7` (Initialize locale before crash reporting)
- File: `src/global.zig`
- Summary:
  - Moves `ensureLocale()` and `syncEnviron()` before Ghostty's crash reporting
    init so Darwin `setlocale` completes before Sentry starts its background
    initialization thread.
  - Fixes the cmux INTERNAL TestFlight crash from August 2, 2026, where build
    `20260801151612` crashed in `ghostty_init + 1388` while the main thread was
    in `setlocale` from `GhosttyRuntime.init`.
- Conflict note:
  - Preserve this ordering during future `global.init` merges: process-wide
    locale mutation must stay before any Ghostty-owned background thread starts.

### Empty opener stderr diagnostics

- Commits:
  - `45aec50de` (test: cover spawned open stderr reader log bound)
  - `19d03fa4d` (os/open: skip empty stderr diagnostics)
- File: `src/os/open.zig`
- Summary:
  - Runs the stderr drain against a real spawned process that writes 40 blank
    lines and exits, with a one-second timeout proving the reader thread reaches
    EOF instead of spinning.
  - Requires fewer than 10 repeated blank-line diagnostics in that capture
    window.
  - Continues consuming blank stderr lines so the opener can exit, but does not
    send content-free `open stderr=` records to macOS unified logging.
- Conflict note:
  - Preserve delimiter consumption, the EOF timeout coverage, and draining
    after the reporting cap. Suppressing a log must never suppress the read
    that advances the pipe.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-19d03fa4d0161e60e02de2e42601992be0c001c3-crashsubdir-cmux-crash-sentry-off-v1
  - SHA-256 `d2842bb7778a4e8d5a5a5f57ce6a85508630e3184ba46c1ca1ae5cbe1655472f`
    is pinned in `scripts/ghosttykit-checksums.txt`.

### Atomic bracketed paste delivery

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/194
- Patch commits:
  - `7ad529298` (test: cover atomic bracketed paste encoding)
  - `f27772d10` (fix: enqueue bracketed paste atomically)
- Current cmux Ghostty submodule pin and artifact commit:
  - `f76c132e5` (descends from the atomic-paste patch and retains the
    `11aa609d7` VT stream-boundary API required by current cmux TUI code)
- Files:
  - `src/input/paste.zig`
  - `src/Surface.zig`
- Summary:
  - Encodes the opening fence, sanitized payload, and closing fence into one
    owned buffer.
  - Sends that buffer through the termio mailbox as one write request, so
    parser-generated mode, device, and focus replies cannot be inserted inside
    a bracketed paste and desynchronize the foreground application's input
    parser.
- Conflict note:
  - Preserve the single-message boundary when paste encoding or termio write
    ownership changes. Splitting the three segments back into independent
    mailbox messages reintroduces the ordering race.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-f76c132e526f124fe4aaebd39f516751656844bc-crashsubdir-cmux-crash-sentry-off-v1
  - SHA-256 `af9f8f12e6f41ffe00b5b65f150bb887b19dc752e47d20d3c351696c803509af`
    is pinned in `scripts/ghosttykit-checksums.txt`.

### Initial cmux theme-picker render

- Commit: `5068b3a37` (fix: render cmux theme picker before input)
- File: `src/cli/list_themes.zig`
- Summary:
  - Initializes the terminal dimensions, renders the theme picker, and flushes
    the first frame before waiting for input, so the picker does not open blank.
  - Merges cleanly with the `abcf5697d` Sentry initialization fix; no conflict
    resolution was required.
- Artifact:
  - https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-59f2b5d2ec67a5f9dfe9138f6e5a4353b75d238e-crashsubdir-cmux-crash-v1
  - SHA-256 `3767b7bba0931f9cab359d0c8147885e14a2b6ce420044e5946b4b823fc093da`
    is pinned in `scripts/ghosttykit-checksums.txt`.

### Semantic prompt row lifecycle

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/176
- Commits:
  - `afcda52a2` (terminal: test prompt mark cleared by output overwrite)
  - `2d6e944e3` (terminal: clear stale prompt marks on output overwrite)
- Files:
  - `src/terminal/Terminal.zig`
- Summary:
  - Clears a row's OSC 133 prompt or prompt-continuation mark when printable
    output actually overwrites that row.
  - Applies the same invariant to scalar printing and the batched narrow/wide
    print path, including a wide-character spacer written before wrapping.
  - Preserves historical prompt metadata unless output replaces content on
    that row, so prompt navigation remains intact while prompt-aware clear
    logic cannot mistake repainted TUI output for a live shell prompt.
  - Conflict note: every printable-output path that writes cells directly must
    clear stale row-level prompt metadata for each row it mutates. Do not move
    this responsibility into CSI erase handling or a specific shell protocol
    transition.

### Hidden macOS renderer reclamation

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/153
  - https://github.com/manaflow-ai/ghostty/pull/165
  - https://github.com/manaflow-ai/ghostty/pull/166
  - https://github.com/manaflow-ai/ghostty/pull/167
  - https://github.com/manaflow-ai/ghostty/pull/168
  - Integration: https://github.com/manaflow-ai/ghostty/pull/169
  - Retry deadline hardening: https://github.com/manaflow-ai/ghostty/pull/170
- Commits:
  - `1de584d1e` (test: require lossless renderer realization requests)
  - `517a4c75a` (renderer: reclaim hidden macOS tab GPU memory)
  - `cc4ac8141` (test: require shared standard Metal pipelines)
  - `921d4efaa` (renderer: share standard Metal pipelines)
  - `f9d7262e1` (test: prevent concurrent Metal pipeline compilation)
  - `1e8aecd93` (renderer: serialize standard Metal pipeline creation)
  - `267541adf` (test: preserve Metal pipelines across renderer handoffs)
  - `b2c78d61a` (renderer: retain standard Metal pipelines across handoffs)
  - `e5702c1ab` (test: keep selected key tabs renderer-visible)
  - `19555c20f` (macos: keep selected key tab renderer visible)
  - `9ee855755` (test: recycle Metal command queues on renderer release)
  - `88fe92c27` (renderer: release hidden Metal command queues)
  - `532bbb0a5` (test: reclaim deselected tab renderers synchronously)
  - `7d0009af6` (macos: reclaim deselected tab renderers immediately)
  - `68ffad656` (test: prevent main-queue renderer teardown deadlock)
  - `7b24d1c5d` (renderer: avoid main-queue teardown deadlock)
  - `0f2b10bad` (test: require renderer-owned Metal resource lifetimes)
  - `232b24bf2` (renderer: release duplicate Metal resource retention)
  - `99439d40e` (test: cover deferred IOSurface clear ordering)
  - `24cf22453` (renderer: harden hidden-tab recovery)
  - `5faee251a` (renderer: close recovery lifetime edges)
  - `941791f5b` (test: cover renderer recovery failure edges)
  - `2c48281d4` (renderer: close recovery allocation gaps)
  - `1d7602ab3` (test: cover renderer restore lifecycle gaps)
  - `978e08759` (renderer: complete restore transaction semantics)
  - `970dbe093` (test: preserve forced renderer rebuild requests)
  - `13a8b53d3` (renderer: preserve forced rebuild transactions)
  - `735157526` (test: stop retrying missing renderer surfaces)
  - `1968317a3` (macos: stop retrying missing renderer surfaces)
  - `2907a1959` (test: preserve compositor-owned targets during clear)
  - `5495e912d` (renderer: preserve compositor-owned targets through clear)
  - `ce4d4842b` (test: require nonpurging target release)
  - `288fa8cac` (renderer: release presented targets without purge)
  - `bef29c98f` (test: hand external renderer retries to loop owner)
  - `facfef23a` (renderer: hand external retries to loop owner)
  - `bcc7fc4bd` (test: reject stale renderer retry delivery)
  - `2013a9c3d` (renderer: reject stale realization retry delivery)
  - `41aeef311` (test: invalidate retry while claiming request)
  - `8b1781336` (renderer: invalidate retry while claiming request)
  - `a255f34f2` (test: cover custom shader and tab observer reuse)
  - `f010d69af` (renderer: share custom pipelines and tab observers)
  - `7e783145b` (renderer: harden shared shader cache diagnostics)
  - `357f582b3` (test: cover stale tab callbacks and shader retries)
  - `074c0f7b7` (fix renderer cache and tab callback races)
  - `b88d39586` (test: classify custom shader failures as recoverable)
  - `ed67f2b59` (merge current fork main and preserve the Zig 0.16 port)
  - `67e76e130` (test: cover failed shader restore backoff)
  - `9fff00fc4` (fix: back off failed custom shader restores)
  - `a1e727ad2` (fix: tolerate matching retained shader entries)
  - `173623b9d` (test: cover live shader failure backoff)
  - `78621f8ce` (fix: key shader retries to compile attempts)
  - `29cbadf15` (test: reset resolved renderer retry deadlines)
  - `f9b38609a` (test: replace obsolete renderer retry handoffs)
  - `45abb8a2d` (fix: reset resolved renderer retry deadlines)
  - `e7d06af34` (fix: generation-tag renderer retry timers)
  - `cd1f8e012` (test: update renderer retry request assertion)
- Files:
  - `include/ghostty.h`
  - `macos/Sources/Features/Terminal/BaseTerminalController.swift`
  - `macos/Sources/Ghostty/Surface View/SurfaceView_AppKit.swift`
  - `macos/Tests/Ghostty/RendererTabSelectionTests.swift`
  - `src/apprt/embedded.zig`
  - `src/renderer.zig`
  - `src/renderer/Metal.zig`
  - `src/renderer/Thread.zig`
  - `src/renderer/generic.zig`
  - `src/renderer/message.zig`
  - `src/renderer/metal/IOSurfaceLayer.zig`
  - `src/renderer/metal/Frame.zig`
  - `src/renderer/metal/Target.zig`
  - `src/renderer/metal/Texture.zig`
  - `src/renderer/metal/api.zig`
  - `src/renderer/metal/buffer.zig`
  - `src/renderer/metal/shaders.zig`
- Summary:
  - Reclaims a deselected native tab's renderer while retaining its PTY,
    terminal state, scrollback, and surface.
  - Publishes renderer lifecycle state losslessly outside the bounded mailbox
    and retries fallible GPU restoration with bounded backoff.
  - Exposes one forced renderer rebuild transaction so an unrealize/realize
    transition cannot be coalesced away when a hidden surface becomes ready.
  - Drains outstanding frame leases and detaches the compositor layer before
    releasing teardown-only Metal resources.
  - Stops retrying reclamation when a native macOS surface no longer exists,
    instead of waking the renderer indefinitely for a surface that cannot
    return.
  - Keeps compositor-owned IOSurfaces alive until the queued layer clear has
    finished, and releases presented targets without making shared IOSurfaces
    purgeable.
  - Hands external-render retry scheduling back to the xev loop owner instead
    of mutating loop timers from the iOS external render queue.
  - Tags retries with publication generations and invalidates them atomically
    while claiming newer requests, so stale retries cannot override the latest
    external-render state.
  - Validates generation-tagged timer requests immediately before xev reset,
    rejects stale expirations, and resets the retry backoff after successful
    resolution so delayed handoffs cannot inherit or overwrite fresh deadlines.
  - Shares immutable standard shader pipelines by Metal device and pixel
    format while preserving renderer-owned resources and transactional cleanup.
  - Shares custom shader pipelines by device, pixel format, and source across
    renderer handoffs, retains one idle custom configuration, evicts older
    configurations, and retains one identical compiler-failure fallback for a
    source-keyed, non-sliding 30-second retry window starting when compilation
    fails, independent of renderer reference lifetime.
  - Elects one native-tab observation owner per tab group and binds queued
    callbacks to the group that emitted them, avoiding quadratic callbacks and
    stale callbacks that could orphan observation ownership.
  - Observes native tab selection conservatively and avoids synchronous
    renderer-to-main waits during teardown.
  - Conflict note: future renderer lifecycle work must preserve lossless
    realization publication, forced rebuild transactions, bounded recovery,
    compositor-owned IOSurface lifetimes, loop-owned retry timers,
    generation-checked retry delivery, atomic request claiming, bounded shared
    custom-pipeline retention, compile-attempt-owned compiler-failure backoff,
    single-owner tab observation, conservative tab selection, and off-main
    teardown without synchronous main-queue waits.

### Resolved font-binding action callbacks

- Commits:
  - Original branch:
    - `e6aa4fddb` (test: cover native font action callbacks)
    - `80d7fb35a` (feat: emit resolved font binding actions)
  - Reapplied on current fork main:
    - `9242f2cec` (test: cover native font action callbacks)
    - `bc1d15f1b` (feat: emit resolved font binding actions)
    - `2803ccfe1` (docs: clarify font action callback reentrancy)
- Files:
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
- Summary:
  - Adds a one-shot per-surface C callback for successfully performed increase,
    decrease, reset, and absolute font-size binding actions.
  - Reports the resolved action plus previous and current point sizes and
    adjusted-state flags after Ghostty applies the native mutation.
  - Keeps callback ownership on the exact embedded surface, with synchronous
    GUI-thread delivery and userdata valid through surface teardown.
  - Conflict note: future font-action routing must emit only after a successful
    native mutation, preserve chained and custom binding semantics, keep
    callback userdata alive until `ghostty_surface_free` returns, and never
    destroy or otherwise reenter the surface from the synchronous callback.

The previously pinned `88357634c4` universal ReleaseFast GhosttyKit archive
combines the initial theme-picker render and semantic prompt lifecycle fixes.
It was built
with Zig 0.16.0 and is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-88357634c4dbadc87981e2ebb64eb599c53aa012-crashsubdir-cmux-crash-v1
with its SHA-256 pinned in `scripts/ghosttykit-checksums.txt`. The published
asset was downloaded again, passed `scripts/validate-xcframework-archive.py`,
and matched SHA-256
`0448351c3f8b07fd2698c905260a97d064e4e186d0544766965effb41aedfbd5`.

The earlier `da1ddcf41` universal ReleaseFast GhosttyKit archive was built with
Zig 0.16.0. It is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-da1ddcf41f6fd763c39bde4c69d1ac7323cb9bd0-crashsubdir-cmux-crash-v1
and its SHA-256 is pinned in `scripts/ghosttykit-checksums.txt`. The published
asset was downloaded again, passed `scripts/validate-xcframework-archive.py`,
and matched SHA-256
`51bb73625dd8e53a98675fb75dc573931ab3b65646e02e5f0ef6bf7db89308da`.

### Ordered writes survive transient backpressure

- Commits:
  - `99335171e` (test: retain queued writes through backpressure)
  - `2f6ee7b3d` (fix: preserve queued writes through backpressure)
  - `d74e17608` (test: compile queued writes without WouldBlock)
  - `982a723ff` (fix: accept backend-specific write errors)
- Files:
  - `vendor/libxev/src/watcher/stream.zig`
  - `vendor/libxev/VENDORED.md`
- Summary:
  - Keeps the current ordered write request at the queue head when the backend
    reports transient `error.WouldBlock`, resubmitting the same buffer without
    notifying the client or advancing later requests.
  - Preserves the existing partial-write behavior while making libxev's
    ordered queue the single owner of both partial progress and transient
    backpressure.
  - Adds a deterministic fake-backend regression test with two queued writes.
    It injects `WouldBlock` into the head request and verifies that neither a
    client completion nor scheduling of the later request can occur.
  - Instantiates the ordered-write path with a backend whose write error set
    does not contain `WouldBlock`, preserving compilation and terminal-error
    behavior for non-kqueue backends.
  - Conflict note: future ordered-stream changes must retain the head request
    across both short successful writes and transient `WouldBlock` results.
    Only a complete write or terminal error may pop it and schedule its
    successor. Keep the error discriminator widened to `anyerror` so the
    `WouldBlock` branch remains valid for backend-specific error sets that
    cannot produce that error.

### `os/open` stderr drain spin and zombie leak

`openThread` drained a spawned child's stderr with
`std.Io.Reader.takeDelimiterExclusive`, which advances only *up to* the
delimiter. Once the seek position sits on a `\n` it returns a zero-length slice
forever, without progressing and without erroring, so the loop spun at 100% CPU
after the very first stderr line, emitting empty `open stderr=` records until
macOS throttled the process-wide logging firehose
(`__FIREHOSE_CLIENT_THROTTLED_DUE_TO_HEAVY_LOGGING__`, which makes *every*
`os_log` call in the process expensive). `exe.wait()` was only reachable by
exiting that loop, so the child was never reaped either.

Measured live on cmux 0.64.20 after ~1 day uptime: 11 zombie children matched
one-for-one by 11 threads burning ~12.4% CPU each, ~95% of the process total
(500-600% observed), each with 94-97% of its stack inside
`zig_os_log_with_type`.

The fix switches to `takeDelimiter` (consumes the delimiter, reports
end-of-stream as `null`), reaps via `defer` so `wait()` is unconditional, and
caps reporting at 32 lines while still draining so a child blocked writing into
a full pipe can finish and exit. The drain loop is extracted as `drainStderr`
with tests covering termination, blank-line input, and the reporting cap.

- Commits:
  - `8f31fb57c` (os/open: stop the stderr drain from spinning and leaking zombies)
- Files:
  - `src/os/open.zig`

The intermediate `8f31fb57c` universal ReleaseFast GhosttyKit archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-8f31fb57cde291e7b8fecb46203bc398c44459f4-crashsubdir-cmux-crash-v1
and its SHA-256 is pinned in `scripts/ghosttykit-checksums.txt`.

### Inherited from `af4dfb43f`

The common base for both merged lines is `af4dfb43f`, the reviewed head of
https://github.com/manaflow-ai/ghostty/pull/152. It adds teardown-safe action
lease release on top of transactional menu-owned key binding consumption and
modifier-independent paired-release tracking from
https://github.com/manaflow-ai/ghostty/pull/151, based on the current
`manaflow-ai/ghostty` `main`, including the synchronous embedder teardown from
https://github.com/manaflow-ai/ghostty/pull/146 and the render-grid work from
https://github.com/manaflow-ai/ghostty/pull/147.

`4cc0933cf` adds the screen-anchored render-grid export for the iOS
local-scrollback scroll work: `buildRenderGridJson` gains an active-area
anchor mode, every export carries `history_rows` + `row_space_revision`
(scrollbar semantics; revision bumps on trim/eviction/reflow/erase), and the
new C export `ghostty_surface_render_grid_json_v2` takes the anchor flag.
Existing exports keep viewport anchoring byte-for-byte unchanged. Files:
`src/apprt/embedded.zig`, `include/ghostty.h`. The line's earlier swap-chain
rotation commit (`d2fc392de`, the iOS frozen-presents root-cause fix) was
independently landed on `main` as the byte-identical serial frame-lease
rotation (https://github.com/manaflow-ai/ghostty/pull/145); the merge keeps
`main`'s version.

On the `main` side: the complete renderer scheduling hardening landed
through https://github.com/manaflow-ai/ghostty/pull/136 after the initial
bounded-turn fix in https://github.com/manaflow-ai/ghostty/pull/135. Reliable
external redraw delivery and surface lifetime retention landed through
https://github.com/manaflow-ai/ghostty/pull/139. The owned-userdata experiment
from https://github.com/manaflow-ai/ghostty/pull/140 was superseded by the
synchronous teardown contract in
https://github.com/manaflow-ai/ghostty/pull/146. Serial frame-lease rotation
landed through https://github.com/manaflow-ai/ghostty/pull/145. Dead PTY reader
and child cleanup landed through
https://github.com/manaflow-ai/ghostty/pull/143. The cumulative external
frontend integration landed through
https://github.com/manaflow-ai/ghostty/pull/128, and the earlier stacked PRs
https://github.com/manaflow-ai/ghostty/pull/127,
https://github.com/manaflow-ai/ghostty/pull/123, and
https://github.com/manaflow-ai/ghostty/pull/122 are now merged or superseded.
The nonblocking renderer lifecycle fix landed through
https://github.com/manaflow-ai/ghostty/pull/132 before that cumulative merge.
The resulting main line supplies the external-frontend renderer contract used
by cmux Browser, exact cursor state for process-separated terminal mirrors,
mutable-default color reset semantics, nonblocking embedded lifecycle updates,
and the product-main renderer/link fixes described below. It also bounds each
renderer mailbox drain turn so continuous producers cannot starve lifecycle
processing or rendering.

The mailbox line is integrated into the pinned `cd1f8e012` universal
ReleaseFast GhosttyKit archive published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-cd1f8e0120f534cabc7d89257baccc42c166d369-crashsubdir-cmux-crash-v1
and its SHA-256 is pinned in `scripts/ghosttykit-checksums.txt`.

The ordered-write integration archive `dfe719016` and its component
`982a723ff` and `2258bea96` universal ReleaseFast GhosttyKit archives remain
published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-dfe719016d70140f2f6ffad54021b254b120d13e-crashsubdir-cmux-crash-v1,
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-982a723ffe5c239dd2d64e409366397135e3dab1-crashsubdir-cmux-crash-v1
and
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-2258bea96ddc005156beceb741b7dabb283ec615-crashsubdir-cmux-crash-v1,
with their SHA-256 values retained in `scripts/ghosttykit-checksums.txt`.

The previous `0b1734f1e` universal ReleaseFast GhosttyKit archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-0b1734f1eeca32ff6e0c17af2c95641639e682ba-crashsubdir-cmux-crash-v1.

### Bounded app mailbox turns

- Commits:
  - `6a8cdbc7a` (test: reproduce app mailbox drain starvation)
  - `2258bea96` (fix: bound app mailbox drain turns)
- File:
  - `src/App.zig`
- Summary:
  - Limits one app-thread mailbox turn to the queue depth observed when the
    turn begins, so concurrent renderer and terminal producers cannot keep a
    runtime's main thread inside `App.drainMailbox` indefinitely.
  - Preserves FIFO ordering and the existing bounded-queue backpressure while
    explicitly waking another app tick when messages remain, including after
    an early quit or message-handler failure.
  - Covers the exact producer-refill mechanism with a deterministic test that
    injects more app messages while the starting batch is being handled.
  - Conflict note: future app-loop changes must preserve the finite
    start-of-turn snapshot and an explicit continuation for messages left
    behind. Do not restore a producer-refillable drain-until-empty loop.

The issue-branch `2258bea96` universal ReleaseFast GhosttyKit archive is
published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-2258bea96ddc005156beceb741b7dabb283ec615-crashsubdir-cmux-crash-v1
and its SHA-256 is pinned in `scripts/ghosttykit-checksums.txt`.

The integrated `cd1f8e012` universal ReleaseFast GhosttyKit archive is
published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-cd1f8e0120f534cabc7d89257baccc42c166d369-crashsubdir-cmux-crash-v1
and its SHA-256 is pinned in `scripts/ghosttykit-checksums.txt`. Verification
covered the archive layout and plist, absence of AppleDouble entries, every
declared architecture, and `_ghostty_surface_rebuild_renderer` plus
`_ghostty_init` in all three static-library slices.

### PTY reader and child lifecycle teardown

- Commits:
  - `8bf503f98` (test: cover dead PTY and child cleanup)
  - `5ef5cba63` (fix: terminate dead PTY readers and reap children)
- File:
  - `src/termio/Exec.zig`
- Summary:
  - Treats a zero-byte PTY read as authoritative EOF instead of returning to
    `poll()`, preventing an `io-gather` thread from spinning when a dead
    descriptor remains permanently readable without `POLLHUP`.
  - Handles `POLLHUP`, `POLLERR`, and `POLLNVAL` as terminal conditions while
    draining any readable tail bytes before the gather pipeline exits.
  - Gives surface teardown a nonblocking `waitpid` fallback when Darwin no
    longer exposes an already-exited child through `getpgid`, while accepting
    `ECHILD` when the normal process watcher won the reaping race.
  - Conflict note: future PTY read-pipeline changes must keep EOF independent
    of platform-specific poll flags, and process teardown must leave exactly
    one owner consuming every direct child's wait status.

### Bounded renderer mailbox turns and continuation recovery

- Commits:
  - `188d31a97` (fix: bound renderer mailbox drain turns)
  - `18c3fd311` (renderer: preserve progress across wake errors)
  - `727a7dc02` (fix: drain external renderer continuations)
  - `994fee1b0` (merge the complete bounded-drain follow-up)
- Files:
  - `src/datastruct/blocking_queue.zig`
  - `src/renderer/Thread.zig`
- Summary:
  - Limits one renderer turn to the mailbox depth observed when the turn
    begins. Messages added by concurrent producers remain FIFO-ordered for the
    next turn.
  - Applies latest-value lifecycle state and performs the pending render after
    every bounded batch, even when terminal output keeps refilling the mailbox.
  - Rechecks after rendering and explicitly re-wakes the normal renderer when
    work arrived during either the drain or render, because producer
    notifications may have coalesced with the wake being handled.
  - External iOS rendering, which permanently disables the xev callback, drains
    each finite continuation batch until quiescent on its serial render queue.
  - Restores failed focus/display lifecycle requests only when their atomic
    slots are still empty, preserving newer concurrent publications and making
    focus application transactional for a later retry.
  - Conflict note: future renderer-loop changes must preserve bounded progress
    for lifecycle state and rendering, normal-path post-render re-wakes, and
    external-path continuation consumption. Do not replace the snapshot drain
    with an unbounded producer-refillable drain-until-empty loop.

### External redraw delivery and surface lifetime

- Commits:
  - `d1efafd78` (fix: retain rejected external redraw requests)
  - `62e1de720` (fix: ticket external redraw deliveries)
  - `741b11662` (fix: bind redraw tickets to surface lifetimes)
  - `cf1dee45d` (fix: retain surfaces through app action dispatch)
  - `d3265f4c5` (merge the reviewed redraw-delivery follow-up)
- Files:
  - `src/App.zig`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/apprt/gtk/Surface.zig`
  - `src/renderer/Thread.zig`
- Summary:
  - Assigns one generation-scoped redraw ticket to each external surface so a
    rejected app-mailbox enqueue has one retained retry owner.
  - Distinguishes queued work from enqueue failure, retries only after mailbox
    capacity returns, and rejects stale acknowledgments or allocator-address
    reuse from an older surface lifetime.
  - Retains the surface allocation while the host render action is dispatched,
    allowing reentrant teardown to unregister immediately while deferring final
    destruction until the callback returns.
  - Conflict note: external redraw changes must preserve per-surface ticket
    ownership, generation checks, enqueue-failure retry ownership, and the app
    action lifetime lease. A raw surface pointer is not a sufficient delivery
    identity across asynchronous dispatch.

### Synchronous embedder teardown and host-owned userdata

- Pull request:
  - https://github.com/manaflow-ai/ghostty/pull/152
- Commits:
  - `7541eb3db` (revert the owned-userdata lease layer)
  - `b47e5cac2` (fix: complete surface teardown before free returns)
  - `ff36ae8ac` (fix: serialize teardown with cross-thread actions)
  - `28c0f9bf5` (test: order cross-thread teardown assertions)
  - `518ac28d5` (merge the synchronous teardown fix)
  - `b8efe0f45` (test: cover action release teardown ordering)
  - `af4dfb43f` (fix: release action lease before teardown wake)
- Files:
  - `include/ghostty.h`
  - `src/App.zig`
  - `src/apprt/embedded.zig`
- Summary:
  - Removes `ghostty_surface_new_with_owned_userdata`; embedded surfaces again
    borrow callback userdata supplied through `ghostty_surface_config_s`.
  - Makes `ghostty_surface_free` synchronously stop renderer and IO callbacks
    before returning, including serialization with cross-thread app actions.
  - Retains only the outer surface allocation when teardown is reentrant from
    an app action. The live core is still destroyed synchronously.
  - Requires the embedder to retain callback userdata until
    `ghostty_surface_free` returns, then release it exactly once.
  - Drops the action's allocation reference before publishing a drained action
    count and waking teardown, so the embedder cannot free the app while the
    action still needs its allocator.
  - Conflict note: future teardown changes must preserve synchronous callback
    quiescence and release action references before advertising that the final
    action has drained. Embedders may not release borrowed userdata before
    `ghostty_surface_free` returns.

### Transactional menu-owned key bindings and paired releases

- Pull requests:
  - https://github.com/manaflow-ai/ghostty/pull/150
  - https://github.com/manaflow-ai/ghostty/pull/151
- Commits:
  - `1509cc596` (test: cover menu-owned binding eligibility)
  - `22d6c589f` (fix: preserve menu binding key lifecycle)
  - `985dd1e96` (test: cover modifier-first binding release)
  - `d9311bb99` (fix: pair binding release without modifiers)
- Files:
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/input/Binding.zig`
  - `src/input/key.zig`
- Summary:
  - Adds `ghostty_surface_key_consume_if_menu_action` for a native menu miss to
    atomically resolve and consume only the requested focused-surface action.
  - Accepts only an exact root, single-action, consumed, performable binding
    while no key sequence or key table is active.
  - Records the trigger in Ghostty so a reported paired key release is consumed
    without encoding terminal input.
  - Pairs the release by physical key and unshifted codepoint instead of live
    modifiers, so releasing Command before C does not leak C's key-up event.
  - Clears prior release ownership when a later press or repeat starts a new
    same-key transaction, then records it again only if Ghostty consumes that
    event. Duplicate releases remain consumed without swallowing a later
    forwarded key lifecycle.
  - Leaves unconsumed, app-wide, all-surface, chained, sequence, key-table, and
    custom action bindings to normal Ghostty key processing.
  - Conflict note: menu routing must use this transaction instead of querying
    binding identity in one call and submitting the key in another. The
    eligibility decision and paired release state must remain atomic. Release
    ownership must stay modifier-independent and expire before a new same-key
    press or repeat is resolved.

### Nonblocking renderer lifecycle state

- Commits:
  - `2d99010ff` (test: cover nonblocking renderer lifecycle state)
  - `ca21db1bb` (fix: publish renderer lifecycle state without blocking)
  - `ade1de1f4` (merge the then-current fork `main`)
  - `98c95ac88` (merge the lifecycle fix through fork PR #132)
- Files:
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/renderer/Thread.zig`
- Summary:
  - Publishes surface visibility, focus, and macOS display ID into independent
    atomic latest-value slots instead of waiting for capacity in the bounded
    renderer mailbox.
  - Applies those coalesced values on the renderer thread after ordered mailbox
    work, so an older compatibility message cannot overwrite a newer lifecycle
    request.
  - Keeps embedder UI executors nonblocking even when the renderer thread is
    wedged or its mailbox is full. The renderer wakeup remains the signal that
    drives the next drain.
  - Conflict note: future surface lifecycle or renderer-mailbox changes must
    preserve the invariant that UI-thread visibility, focus, and display-ID
    calls never wait for renderer progress. New idempotent lifecycle fields
    should use the same latest-value publication path rather than a `.forever`
    mailbox push.

### External frontend rendering and recovery

- Commits:
  - `581dbf264` (embedded: add manual mirror IO mode)
  - `9a391205c` (feat: add external Metal presenter ABI)
  - `0f400d0f5` (feat: serialize worker recovery state)
  - `ad5d0124c` (merge the external presenter and manual-renderer lines)
  - `d0dc34b2a` (embedded: pin combined cmux surface ABI)
  - `8c645641a` (embedded: add leased external Metal frames)
- Files:
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/renderer/external_frame.zig`
  - `src/renderer/frame_lease.zig`
  - `src/renderer/Metal.zig`
  - `src/renderer/OpenGL.zig`
  - `src/termio/Manual.zig`
- Summary:
  - Adds windowless Metal presentation for an external frontend. Completed
    IOSurface frames carry explicit frame and host-context tokens; the host
    either drops the frame or acquires a lease and releases that exact lease
    when it is finished presenting.
  - Keeps manual-mirror terminal I/O under the embedder's authority, including
    startup PTY teeing, parser-response suppression, serialized configuration,
    and an atomic VT-tail/output-sequence snapshot for worker recovery.
  - Retains the embedder-owned OpenGL path while assigning stable, distinct
    platform ABI values to OpenGL, ordinary external Metal, and leased external
    Metal surfaces.
  - Conflict note: renderer refactors must preserve exact frame ownership,
    one-release-per-acquired-lease semantics, and the atomic recovery snapshot.
    Platform enum values and the combined surface ABI are externally consumed
    and must not be renumbered implicitly.

### Serial frame-lease rotation

- Commits:
  - `3a43d5edc` (test: require serial frame slot rotation)
  - `fcafac572` (fix: rotate serial frame leases)
  - `50ad1963d` (merge the frame-lease rotation fix)
- File:
  - `src/renderer/frame_lease.zig`
- Summary:
  - Rotates the free-slot search after every successful acquisition. A serial
    producer therefore presents distinct IOSurface objects even when each Metal
    frame completes before the next input event.
  - Preserves exact-slot ownership, generation tokens, out-of-order release
    safety, and semaphore backpressure; only the choice among currently free
    slots changes.
  - Prevents Core Animation from deduplicating repeated assignments of one
    IOSurface while its pixels change underneath it, which otherwise batches
    low-rate terminal echo until unrelated layer activity triggers recomposition.
  - Conflict note: future lease-pool refactors must retain round-robin selection
    among free slots. A fixed first-free scan reintroduces serial-render stalls
    even when every GPU completion and renderer wake is timely.

### Cursor visual and replay continuity state

- Commits:
  - `9a614e570` (terminal: expose effective cursor visual state)
  - `fa8e3b18b` (terminal: expose screen activity token)
  - `71ed4f8f6` (terminal: expose cursor semantic activity)
- Files:
  - `include/ghostty/vt/terminal.h`
  - `src/terminal/c/terminal.zig`
  - `src/terminal/stream_terminal.zig`
- Summary:
  - Exposes the active screen's resolved cursor shape and terminal-wide DEC
    mode 12 blink state separately from the SGR cell cursor-style getter.
  - Exposes opaque wrapping screen-activity and cursor-activity tokens. A
    process-separated frontend compares them only for inequality so it can
    replay resets, alternate-screen round trips, and same-value semantic
    changes that the final visible shape/blink pair alone cannot reveal.
  - Conflict note: DECSCUSR, DEC mode 12, alternate-screen transitions, full
    reset, and embedder-default changes must continue advancing the appropriate
    activity token even when the resolved visual pair is unchanged.

### Dynamic colors follow mutable defaults

- Commit: `d6f611a30` (terminal: let color resets follow mutable defaults)
- Files:
  - `src/terminal/color.zig`
  - `src/terminal/c/render.zig`
- Summary:
  - OSC 110, 111, and 112 clear their foreground, background, and cursor
    overrides instead of copying the current default into the override slot.
    A later C API default-color update therefore becomes visible in an already
    attached render state.
  - Covers override, reset, and subsequent mutable-default updates while
    reusing one C render state, matching long-lived external frontends.
  - Conflict note: reset must continue to mean "no override"; snapshotting the
    current default recreates stale colors after a later frontend theme update.

### Unindented hard-newline link continuations

- Pull request: https://github.com/manaflow-ai/ghostty/pull/134
- Commits:
  - `823641e234c3c6bf4bc5badb72261d8a6fc37232` (fix: join unindented wrapped links)
  - `f6b47c8371991a4555f907737e808f161c368661` (merge the link continuation fix)
- Files:
  - `src/Surface.zig`
  - `src/link.zig`
  - `src/link_wrap.zig`
- Summary:
  - Uses one shared continuation classifier for terminal-grid candidate
    expansion and newline normalization, so hover, copy, preview, and open all
    resolve the same complete link.
  - Recognizes unindented hard-newline continuations after link punctuation
    while preserving the existing indented continuation behavior.
  - Keeps conservative boundaries for explicit schemes and roots, semantic
    prompt transitions, unrelated indentation, and trailing sentence
    punctuation.
  - Conflict note: link-grid expansion and newline normalization must continue
    to share the classifier; duplicating the continuation decision can make
    hover and activation disagree.

### Bounded Kitty graphics state

- Pull request: https://github.com/manaflow-ai/ghostty/pull/137
- Commit:
  - `b7feeea5c0ee041f8cb79aace2129efad31df19d` (merge bounded Kitty graphics state)
- Files:
  - `include/ghostty/vt/{kitty_graphics.h,terminal.h,types.h}`
  - `src/lib_vt.zig`
  - `src/terminal/{Screen.zig,Terminal.zig}`
  - `src/terminal/c/{kitty_graphics.zig,main.zig,terminal.zig}`
  - `src/terminal/kitty/{graphics.zig,graphics_exec.zig,graphics_image.zig,graphics_storage.zig,graphics_unicode.zig}`
- Summary:
  - Bounds per-screen Kitty image and placement storage, in-progress image
    loads, allocation sizes, and eviction scans.
  - Exposes the lib-vt C ABI for image and placement enumeration, restores
    image-number aliases, and reports anonymous placement identity.
  - Adds renderer-owned graphics dirty/damage state for incremental external
    snapshots.
  - Applies limit changes atomically and preserves replacements while cleaning
    placement pins during replacement and eviction.
  - Conflict note: future Kitty storage changes must preserve bounded resource
    use, atomic limit updates, alias/enumeration ABI behavior, and placement-pin
    cleanup.

## Reconciled product-main line

The product-main line had advanced independently to `b211341be` while the
external-frontend line advanced to `d6f611a30`. Integration commit
`7c3ddd6f3cd4935f1b6bd10530b1e8e8ec4c9ef9` reconciled both histories, and
merge commit `c55514dd52d806e9aa661ee20381aa19c91c1c09` landed that cumulative
result on `manaflow-ai/ghostty` `main` through
https://github.com/manaflow-ai/ghostty/pull/128. The current submodule pin
therefore includes the indented hard-newline link continuations, tokened
presentation lifetime fixes, leased external frames, recovery snapshots,
cursor continuity state, mutable-default color resets, and nonblocking embedded
lifecycle publication together.

The older `b211341be` universal ReleaseFast archive remains published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-b211341be1ba902e772f57fc67c3e65d35205676-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt` for reproducibility of older
cmux revisions.

### Indented hard-newline link continuations

- Commits:
  - `a1d8997f8` (test: cover indented hard-newline path links)
  - `11dd30a9b` (fix: join indented hard-wrapped links)
  - `6596607d1` (test: cover overlapping wrapped URL matchers)
  - `b5c39a8f7` (fix: align hover matcher priority with clicks)
  - `0a714f958` (test: reject non-link cells in wrapped URLs)
  - `eb9004aa8` (fix: resolve wrapped links from exact terminal cells)
  - `4267fc865` (test: preserve copy-link space trimming)
  - `0768b05d2` (fix: honor copy-link whitespace trimming)
  - `ae379642e` (merge the presentation-token runtime)
  - `828bb0b73` (test: preserve wrapped-path trailing spaces)
  - `8eb1857c4` (fix: retain wrapped-path trailing spaces)
  - `3288abc24` (test: cover inherited presentation callbacks)
  - `fedd33703` (fix: inherit render presentation callbacks)
  - `f1602d2e8` (test: cover reviewed link and render regressions)
  - `5038188f1` (fix: close reviewed render and link gaps)
  - `e4851d3d7` (test: cover presentation teardown and deferral)
  - `da0372405` (fix: harden tokened render completion)
  - `cc1574d2d` (test: cover callback registration lifetime)
  - `91de70f2d` (test: cover OpenGL presentation completion)
  - `56e3fcfd5` (fix: make presentation registration one-shot)
  - `56f0479de` (test: cover stalled Metal teardown lifetime)
  - `ecc2479dd` (test: cover out-of-order frame completion)
  - `34627914a` (test: reject stale frame generations)
  - `d5d3dec57` (fix: make stalled frame teardown lifetime-safe)
  - `79c8c3643` (test: preserve tokened Metal targets through assignment)
  - `f22ef7896` (fix: freeze tokened Metal presentations)
  - `3fa2305e1` (test: cover presentation ownership and GL ordering)
  - `fb97d47a0` (fix: preserve presentation ownership and GL ordering)
  - `fa6e8eae2` (test: cover synchronous presentation reentrancy)
  - `fe44a2ef4` (fix: deliver synchronous presentations after thread cleanup)
  - `79ebe478e` (test: preserve OpenGL presentation errors)
  - `b211341be` (fix: preserve OpenGL presentation errors)
- Files:
  - `build.zig`
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt.zig`
  - `src/apprt/embedded.zig`
  - `src/config/Config.zig`
  - `src/config/url.zig`
  - `src/input/Link.zig`
  - `src/link.zig`
  - `src/link_wrap.zig`
  - `src/renderer.zig`
  - `src/renderer/Metal.zig`
  - `src/renderer/OpenGL.zig`
  - `src/renderer/Thread.zig`
  - `src/renderer/generic.zig`
  - `src/renderer/link.zig`
  - `src/renderer/metal/CompletionLifetime.zig`
  - `src/renderer/metal/Frame.zig`
  - `src/renderer/metal/IOSurfaceLayer.zig`
  - `src/renderer/metal/Target.zig`
  - `src/renderer/opengl/Frame.zig`
- Summary:
  - Resolves each link to one exact value and exact terminal-cell set shared
    by hit testing, open/copy actions, previews, always highlighting, and
    Cmd-hover. Bounding selections are retained only for selection UI.
  - Recognizes conservative hard-newline continuations after URL/path break
    punctuation with 1-16 cells of indentation inside one semantic region.
    Period-ending rows, new rooted or scheme links, and ambiguous bare paths
    after `/` fail closed instead of merging unrelated rows.
  - Excludes indentation and trailing sentence punctuation from both actions
    and highlights. The built-in path matcher uses an unmapped match delimiter
    after joined candidates; custom end-of-input matchers retain literal
    behavior. Copy-link actions still honor the configured trailing-space
    trimming without changing the canonical target used for opening.
  - Applies matcher priority across overlapping candidate scopes, keeps OSC 8
    ownership authoritative, and maps both cells of wide UTF-8 glyphs.
  - Bounds cell, byte, candidate, and regex work; compressed pages stay cold.
    Regex work runs outside the terminal lock and stale snapshots are
    revalidated before results are applied.
  - Keeps the public surface config at 120 bytes and registers each surface's
    callback through a one-shot post-construction setter. Callback state is
    never inherited, and its userdata remains valid until surface destruction.
  - Carries presentation tokens through every backend. Metal uses exact
    in-flight slot ownership plus ref-counted renderer generations, so stalled,
    late, reordered, and post-teardown command-buffer completions cannot touch
    freed renderer or callback state.
  - Freezes each tokened Metal frame onto its rendered IOSurface while a
    replacement target re-enters the swap chain. The queued main-layer update
    retains those exact pixels, applies the size and teardown gates, and only
    then acknowledges the token; ordinary frames keep the allocation-free path.
  - OpenGL blits before its finish fence, preserves blit and cleanup failures,
    and acknowledges only after GPU validation, renderer cleanup, draw-lock
    release, and thread instrumentation. A reentrant callback may free its
    surface because delivery is the thread path's final operation.
  - Conflict note: future link matching changes must keep actions and highlights
    on the shared exact resolver. Renderer changes must preserve one-shot
    registration, exact-frame presentation, teardown cancellation, and final
    callback delivery together.

The presentation-token-only predecessor `24284c3ba` is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-24284c3ba4ebe79860d2b4e8d5d710fde2e1ebd3-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt`.

### Tokened renderer presentation callbacks

- Commits:
  - `d303f9c89` (add tokened render presentation callbacks)
  - `a9d462403` (preserve presentation tokens across render backends)
  - `24284c3ba` (merge fork `main` at `bb30526cd`)
- Files:
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/renderer.zig`
  - `src/renderer/Metal.zig`
  - `src/renderer/OpenGL.zig`
  - `src/renderer/Thread.zig`
  - `src/renderer/generic.zig`
  - `src/renderer/metal/Frame.zig`
  - `src/renderer/metal/IOSurfaceLayer.zig`
  - `src/renderer/opengl/Frame.zig`
- Summary:
  - Adds an explicit render token to the embedded render request and returns
    that token only after the selected target is assigned to the host layer.
  - Preserves the token through Metal, OpenGL, and the generic renderer path so
    a stale command-buffer completion cannot acknowledge a newer iOS replay.
  - Keeps the existing layer-size guard authoritative. A target discarded after
    geometry changes emits no false presentation callback.
  - Conflict note: future renderer refactors must carry the token through every
    backend and invoke the callback only after the exact target assignment.

The previous `bb30526cd` pin contains the merged theme, render-grid,
wrap-aware URL, and authoritative sprite-font shaping changes.

### Authoritative sprite-font shaping runs

- Commits:
  - `a6ca2cca0` (test: preserve sprite runs inside text)
  - `20d11e519` (font/shaper: preserve authoritative sprite runs)
  - `bb30526cd` (merge Ghostty PR #120 into fork `main`)
- Files:
  - `src/font/shaper/coretext.zig`
  - `src/font/shaper/run.zig`
- Summary:
  - Keeps special sprite-font resolutions in their own shaping runs even when
    a surrounding text font also contains the bidi-neutral codepoint.
  - Uses one coalescing predicate for both visual run-boundary discovery and
    logical run construction, so the two phases cannot disagree about whether
    a special glyph belongs to the surrounding text font.
  - Covers a box-drawing sprite between ordinary text runs. The test-only
    commit absorbs the trailing border into the text run; the fix restores
    separate sprite/text/sprite runs.
  - Conflict note: future bidi or shaper changes must preserve special-font
    resolver results as authoritative. Special fonts bypass CoreText and
    HarfBuzz shaping and render their own glyphs.

The previous documented pin `366c801e0` added wrap-aware URL matching across
semantic soft wraps and is reachable from fork `main` through the merged
https://github.com/manaflow-ai/ghostty/pull/118.
The corresponding universal ReleaseFast GhosttyKit archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-366c801e066c37695c2d9be4a6567662bd763ad0-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt`.

The previous `b4b6d69c8` pin introduced an exact Ghostty CLI executable-path
contract for embedded hosts. That commit is reachable from fork `main` through
`67b388b73` and was published via
https://github.com/manaflow-ai/ghostty/pull/115. Its universal ReleaseFast
GhosttyKit archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-b4b6d69c82033e16137266a04b364dc53d16c350-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt`.

### URL matching across semantic soft wraps

- Commits:
  - `e0ab6113a` (test: cover URL links across semantic soft wraps)
  - `eee34d0f9` (fix: match URLs across semantic soft wraps)
  - `cbf65567a` (fix: scope wrapped link candidates by matcher)
  - `ee1e56791` (test: cover idempotent URL link finalization)
  - `30bd02565` (fix: preserve custom matchers across finalization)
  - `366c801e0` (merge Ghostty PR #118 into fork `main`)
- Files:
  - `src/Surface.zig`
  - `src/config/Config.zig`
  - `src/config/url.zig`
  - `src/input/Link.zig`
  - `src/terminal/StringMap.zig`
- Summary:
  - Keeps semantic prompt boundaries for path and custom-link matching, while
    letting explicit-scheme URLs use the complete soft-wrapped logical line
    when a semantic marker divides the line at a visual row boundary.
  - Assigns candidate bounds to each matcher so URL matching can use the wider
    logical line without weakening the narrower scopes for paths or custom
    matchers.
  - Keeps link hover, click, preview, and copy on one selection path; clicking
    any wrapped row yields the same complete URL.
  - Preserves custom matchers when configuration finalization or cloning calls
    `Config.finalize()` repeatedly, with focused regression coverage for that
    idempotence contract.
  - Conflict note: future upstream syncs must preserve the explicit-scheme
    wider scope, matcher-owned candidate bounds, and idempotent custom-matcher
    finalization together.

### Embedded Ghostty CLI path ownership

- `src/termio/Exec.zig` exports `GHOSTTY_BIN` as the exact CLI executable.
  Native Ghostty resolves to its running binary; an embedded host can supply a
  separate helper without assuming the host GUI executable is named `ghostty`.
- The zsh, bash, fish, nushell, and elvish SSH integrations invoke
  `GHOSTTY_BIN` directly. They install no SSH wrapper when an embedded host has
  not supplied a helper, so missing optional CLI support cannot break ordinary
  `ssh`.
- `GHOSTTY_BIN_DIR` remains the directory contract for the independent `path`
  shell-integration feature; it is no longer used to reconstruct a CLI filename.
- Conflict note: future upstream merges must preserve the distinction between
  the exact CLI path (`GHOSTTY_BIN`) and its PATH directory
  (`GHOSTTY_BIN_DIR`) across `src/termio/Exec.zig` and every shell integration.

The earlier fork history below includes terminal-owned scrollbar snapshots,
absolute row-space identity, OSC-boundary geometry, and compare-and-set
absolute-row restoration for notification scrollback replay.

The underlying compression, selection, and full-scrollback changes were
published via
https://github.com/manaflow-ai/ghostty/pull/96 and
https://github.com/manaflow-ai/ghostty/pull/99 and
https://github.com/manaflow-ai/ghostty/pull/104 and
https://github.com/manaflow-ai/ghostty/pull/105 and
https://github.com/manaflow-ai/ghostty/pull/106.

### Notification replay viewport authority

- OSC PWD actions carry the terminal scrollbar snapshot and row-space revision
  from the exact byte position where the replay boundary was parsed.
- `ghostty_surface_scrollbar` reads live terminal geometry without waiting for
  renderer publication.
- `ghostty_surface_scroll_to_row_if_revision` validates the row-space identity,
  scrolls, and returns the resulting geometry under one terminal lock. A reset,
  reflow, screen replacement, surface replacement, or scrollback eviction makes
  a stale request fail closed instead of scrolling the wrong rows.
- Conflict note: keep the PWD snapshot fields ABI-stable in
  `src/apprt/action.zig` / `include/ghostty.h`, preserve the PageList revision
  increments around row renumbering, and keep the embedded compare-and-set API
  adjacent to `ghostty_surface_scrollbar` during future fork merges.

### Upstream TLDR (`d560c645..7e02af879`)

- Terminal memory: idle renderer work now compresses cold scrollback pages,
  typically cutting their resident memory by 70% to 90%; unused page-pool
  backing is returned to the OS; the default logical scrollback limit rises
  from 10 MB to 50 MB.
- Terminal performance: pipelined PTY reads improve measured IO throughput by
  25% to 55%, parser/VT processing is substantially faster, and renderer-state
  lock hold time is reduced.
- libghostty-vt: adds compression scheduling APIs, color query/report APIs,
  Unicode width helpers, absolute-row viewport scrolling, and tracked grid
  references.
- Protocols and correctness: adds Kitty drag-and-drop parsing and fixes PageList
  capacity, ownership, bitmap allocator, cursor-height, and link-allocation
  edge cases.
- macOS: fixes IME preedit commits, quick-terminal sizing after display
  reconnects, and pasteboard handling for file URLs and multiple items.

### Fork integration and conflict notes

1. `src/Surface.zig`: kept the fork's latched Ctrl/Cmd-click semantics while
   adopting upstream's cached release position, drag guard, and renderer-lock
   ownership. The obsolete selection tests were dropped; the fork link-click
   regression test remains.
2. `src/renderer/Thread.zig`: kept cmux's iOS external-drain ownership and
   combined it with upstream's visibility refresh and idle compression
   scheduler. Desktop embedded surfaces therefore get automatic compression
   without a cmux-side timer.
3. `src/terminal/stream_terminal.zig`: used upstream's color-query response
   implementation because it supersedes the fork-only `a78fe53ef` patch while
   retaining terminal-stream APC handling.
4. `src/apprt/embedded.zig`: render-grid JSON snapshots now decode compressed
   nodes through `pagePreservingState`, reuse one temporary decode per page,
   and leave the original scrollback compressed. This prevents iOS snapshot
   streaming from undoing desktop memory savings. Replacement pages are
   acquired before the current page is released, so OOM leaves one valid owner
   for the scope defer instead of double-freeing the prior decode.
5. Fork CI keeps the `ubuntu-latest` aggregate-test fallback and skips
   upstream-only Vouch jobs outside `ghostty-org/ghostty`.
6. Selection changes and screen lifecycle transitions advance a terminal-wide
   atomic activity epoch. Renderer wakes compare the epoch without acquiring
   the terminal mutex, including for hidden surfaces, then invoke
   `selection_changed`. Accessibility callbacks can therefore read the
   selection synchronously without deadlocking or adding lock contention to
   output-heavy surfaces.
7. `selection_changed` is appended after every previously released C action
   tag. The old tail remains numeric value 64 and the new callback is 65, so
   existing binary embedders do not reinterpret later action payloads.
8. `PageListFormatter` decodes compressed history into temporary owned pages
   and frees them after formatting, so full `read-screen` and clipboard reads
   no longer make cold history resident. Temporary decode allocation failures
   propagate as `OutOfMemory` through Zig and C formatter APIs.
9. `ghostty_surface_read_screen_tail_vt` lets cmux preserve terminal history
   while replacing a completed remote-command surface. Ghostty derives the
   newest physical-row suffix from `PageList` pins and formats VT into a fixed
   byte buffer, halving the suffix on overflow so output is never cut inside a
   control sequence or UTF-8 codepoint. The formatter preserves SGR conceal,
   wide/grapheme cells, and compressed-page ownership. Upstream conflicts should
   keep this beside the existing embedded read-text APIs and retain
   `PageListFormatter.pagePreservingState` rather than restoring cold pages.

Verified with Zig 0.15.2: compression, formatter, selection activity, and
libghostty-vt compression tests,
the cmux link-click regression test, the `wasm32-freestanding` libghostty-vt
build, a clean universal GhosttyKit build, tagged cmux reloads `gcmp` and
`gsel2`, and live accessibility reads across select-all, endpoint adjustment,
and clearing.
Prebuilt archive:
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-eb500e9f45c8b6ffa6043350ec1488a42d195406-crashsubdir-cmux-crash-v1

### Previous pin

The previous cmux pin was `5ae712a89`, which added the bounded VT screen-tail
export on top of `e215e78bf`. Before that, `1ae98c991` was superseded by
`e215e78bf` after
full scrollback formatting was changed to preserve compressed storage and
selection notifications moved to a lock-free terminal-wide epoch. The initial
compression merge for this update was `870ed36f9`; it was superseded by
`4117298e4` after the preserved-page OOM ownership fix, by `bdf4baa80` after
the selection notification callback fix, then by `1ae98c991` after preserving
public action tag values. The fork's prior `main` head was
`cc31d54ee`, which merged upstream through `d560c645`; both histories are
ancestors of `e215e78bf`.

### Earlier pin

Previous cmux pinned fork head: `541e5e89d`, which merges the render-grid span
preservation head `1b454eb99` from manaflow-ai/ghostty#89 with the
Arabic/Hebrew RTL shaping head `7a5179843` from manaflow-ai/ghostty#88.

The render-grid change keeps wide or grapheme-backed cells in their own
`cmux.render-grid.v1` spans so mobile replay receives the producer's exact
start column and `cell_width` instead of inferring per-grapheme columns from an
aggregate same-style span.

The RTL series is based on ghostty-org/ghostty#11079 and adds the `itijah` bidi
resolver, extends the shared `uucode` tables with bidi fields, resolves visual
shaping runs per row, sets RTL shaping direction for CoreText/HarfBuzz, and
anchors Arabic combining marks/tashkeel to the correct base cluster. The
cmux-only follow-up commit adapts the new shaper tests to this pinned fork's
`vtStream().nextSlice` void-returning API. The RTL series was validated locally
with:

```bash
cd ghostty
zig build test -Dapp-runtime=none -Demit-macos-app=false -Demit-xcframework=false -Dtest-filter=arabic
zig build test -Dapp-runtime=none -Demit-macos-app=false -Demit-xcframework=false -Dtest-filter=hebrew
zig build test -Dapp-runtime=none -Demit-macos-app=false -Demit-xcframework=false -Dtest-filter=bidi
zig build test -Dapp-runtime=none -Demit-macos-app=false -Demit-xcframework=false -Dtest-filter=RTL
zig build test -Dapp-runtime=none -Demit-macos-app=false -Demit-xcframework=false -Dtest-filter=mixed
zig build test -Dapp-runtime=none -Demit-macos-app=false -Demit-xcframework=false -Dtest-filter=Bengali
```

The corresponding prebuilt archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-541e5e89db0448d5cd85a7b348d8f6a64618c900-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt`.

### 0a) lib-vt OSC color query replies

- Files:
  - `src/terminal/stream_terminal.zig`
- Summary:
  - Adds OSC 4/10/11/12 query replies to the non-termio `TerminalStream` path used by libghostty-vt consumers.
  - Reports known palette/default/override colors through the existing `write_pty` effect in 16-bit `rgb:xxxx/xxxx/xxxx` form, preserving the query's BEL or ST terminator.
  - Leaves unknown dynamic colors unanswered so embedders that have not supplied host defaults preserve the previous silent behavior.
  - Upstreamability: mirrors the existing termio stream handler behavior, but scoped to lib-vt's callback-based reply mechanism.

The previous cmux pinned fork head was `1b454eb99`, which retained the
Darwin-only `ghostty_surface_set_renderer_realized` C API (a
`display_realized` renderer-thread mailbox message that drives
`displayUnrealized()`/`displayRealized()`) on top of `5697db81`. cmux uses it to
release an occluded terminal's GPU renderer resources (Metal swap chain /
IOSurface) while keeping its PTY alive, then rebuild them on re-show. The API
returns whether the message was enqueued so the embedder only advances its
realize/unrealize mirror state on success. The push is `.instant`
(non-blocking) so it never stalls the embedder's main thread waiting on the
renderer. See manaflow-ai/ghostty branch `feat-renderer-realized-offscreen`,
the copy-mode read branches `issue-6170-surface-read-screen-text-main` and
`issue-6170-screen-clipboard-text`, and
https://github.com/manaflow-ai/cmux/issues/4607. The corresponding prebuilt
archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-49cb510f759aa109a5b1d30329583195155e58a4-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt`. The `1b454eb99` render-grid
head's corresponding prebuilt archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-1b454eb999d6f4aea28a18ca0e1500c0477383ef-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt`. The `7a5179843` RTL shaping
head's corresponding prebuilt archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-7a51798436fa2cfcfcc9a2ed1e109ba69bdb68f9-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt`.

The prior head was refreshed from upstream `main` on May 1, 2026.
Earlier cmux pinned fork head: `34cbf180d`, merging the surface registry
serialization for https://github.com/manaflow-ai/cmux/issues/5458 (`e5c962a72`,
landed on cmux `main`) into the iOS render bounded-acquire line (`f78189ac1`)
combined with the cmd-click link refresh under mouse reporting (`df789cd4b`,
manaflow-ai/ghostty#71 and PRs #74 through #79) for
https://github.com/manaflow-ai/cmux/issues/5128. This keeps the previous head's
manual embedded IO patch in https://github.com/manaflow-ai/ghostty/pull/53,
the Metal renderer row rebuild guard for https://github.com/manaflow-ai/cmux/issues/3369,
the URL/path regex bound for spaced file paths followed by prose, and the iOS
render serial-queue bounded acquire fix from manaflow-ai/ghostty#80. This head
keeps the cmux theme picker hooks, exposes the manual surface IO needed by
libghostty iOS clients, bounds shaped glyph iteration during IME/preedit row
rebuilds, prevents Cmd-hover from highlighting normal sentence text after a file
path, and lets Cmd-click open links even while a mouse-reporting alt-screen TUI
(Claude Code, Codex) has grabbed the mouse.
It also supports Ctrl-N and Ctrl-P in the cmux theme picker.
The corresponding prebuilt archive is published at
https://github.com/manaflow-ai/ghostty/releases/tag/xcframework-34cbf180d8917b802d61d9929cfb493594f2ab52-crashsubdir-cmux-crash-v1
and pinned in `scripts/ghosttykit-checksums.txt`.

### 0) Render-grid span column preservation for mobile replay

- Commit: `79b5bb6ee` (render-grid: split nontrivial cells into own spans)
- PR: https://github.com/manaflow-ai/ghostty/pull/89
- Files:
  - `src/apprt/embedded.zig`
- Summary:
  - Forces wide cells and cells with attached grapheme data to close the active
    render-grid span before and after emission.
  - Preserves exact producer columns for mixed-width same-style text, so iOS
    replay no longer has to reconstruct per-grapheme widths from one aggregate
    `cell_width`.
  - Conflict note: this sits in the render-grid JSON encoder's row/cell loop,
    near the span coalescing logic and `appendRenderGridCellText`.

### 1) macOS display link restart on display changes

- Commit: `05cf31b38` (macos: restart display link after display ID change)
- Files:
  - `src/renderer/generic.zig`
- Summary:
  - Restarts the CVDisplayLink when `setMacOSDisplayID` updates the current CGDisplay.
  - Prevents a rare state where vsync is "running" but no callbacks arrive, which can look like a frozen surface until focus/occlusion changes.

### 2) macOS resize stale-frame mitigation

The resize commits are grouped by feature because they touch the same stale-frame replay path and
tend to conflict together during rebases.

- Commits:
  - `a3588ac53` (macos: reduce transient blank/scaled frames during resize)
  - `9ba54a68c` (macos: keep top-left gravity for stale-frame replay)
- Files:
  - `pkg/macos/animation.zig`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/renderer/Metal.zig`
  - `src/renderer/generic.zig`
  - `src/renderer/metal/IOSurfaceLayer.zig`
- Summary:
  - Replays the last rendered frame during resize and keeps its geometry anchored correctly.
  - Reduces transient blank or scaled frames while a macOS window is being resized.

### 3) OSC 99 (kitty) notification parser

- Commits:
  - `2033ffebc` (Add OSC 99 notification parser)
  - `a75615992` (Fix OSC 99 parser for upstream API changes)
- Files:
  - `src/terminal/osc.zig`
  - `src/terminal/osc/parsers.zig`
  - `src/terminal/osc/parsers/kitty_notification.zig`
- Summary:
  - Adds a parser for kitty OSC 99 notifications and wires it into the OSC dispatcher.
  - Adapts the parser to upstream's newer capture API so the cmux OSC 99 hook survives the March 30 upstream sync.

### 4) cmux theme picker helper hooks

- Commits:
  - `66ff6ec4d` (Add cmux theme picker helper hooks)
  - `aa650937d` (Fix cmux theme picker preview writes)
  - `89d3612c9` (Improve cmux theme picker footer contrast)
  - `0dc979889` (Respect system theme in cmux picker)
  - `d9e0ab512` (Skip theme detection in cmux picker)
  - `042cbaaab` (Match Ghostty theme picker startup)
  - `eb34bcdd6` (Harden cmux theme override writes)
  - `04ec69173` (Apply highlighted cmux theme on Enter)
  - `4265d3428` (Apply cmux theme from picker search)
  - `176bd550f` (Add ctrl navigation to cmux theme picker)
- Files:
  - `build.zig`
  - `src/cli/list_themes.zig`
  - `src/main_ghostty.zig`
- Summary:
  - Adds a `zig build cli-helper` step so cmux can bundle Ghostty's CLI helper binary on macOS.
  - Lets `+list-themes` switch into a cmux-managed mode via env vars, writing the cmux theme override file and posting the existing cmux reload notification for live app-wide preview.
  - Keeps the preview UI readable in light mode, matches upstream picker startup behavior, and hardens writes to the cmux-managed theme override file.
  - Restores Enter as the cmux apply action by writing the currently highlighted theme before the picker exits.
  - Applies the highlighted search result when Enter is pressed from search mode in cmux-managed picker sessions.
  - Supports Ctrl-N and Ctrl-P as one-row down/up navigation in cmux-managed picker sessions.

### 5) Color scheme mode 2031 reporting

- Commits:
  - `2be58ee0e` (Fix DECRPM mode 2031 reporting wrong color scheme)
  - `74709c29b` (Send initial color scheme report when mode 2031 is enabled)
- Files:
  - `src/Surface.zig`
  - `src/termio/stream_handler.zig`
- Summary:
  - Keeps Ghostty's mode 2031 color-scheme response aligned with the surface's actual conditional state after config reloads.
  - Sends the initial DSR 997 report as soon as mode 2031 is enabled, which cmux relies on for immediate color-scheme awareness.

### 6) Keyboard copy mode selection C API

- Commits:
  - `0b231db94` (Re-export cmux selection APIs removed from upstream)
  - `46bd03a7` (surface: add absolute screen row text read)
  - `edad0cfec` (surface: format screen row clipboard text)
  - `e81fb65f` (surface: bound screen clipboard text formatting)
  - `aeed68c44` (Expose native keyboard selection geometry)
  - `65505e8c3` (Make keyboard copy navigation atomic)
  - `acefff5de` (Bound copy work and expose runtime cursor style)
  - `7a5d08b7c` (Preserve rich bounded keyboard copies)
  - `4a6c443c3` (Preserve plain bounded clipboard copies)
- PRs:
  - https://github.com/manaflow-ai/ghostty/pull/154
  - https://github.com/manaflow-ai/ghostty/pull/156
  - https://github.com/manaflow-ai/ghostty/pull/157
  - https://github.com/manaflow-ai/ghostty/pull/159
  - https://github.com/manaflow-ai/ghostty/pull/160
- Files:
  - `include/ghostty.h`
  - `src/apprt/embedded.zig`
  - `src/Surface.zig`
  - `src/termio/Termio.zig`
  - `src/terminal/Screen.zig`
  - `src/terminal/Selection.zig`
  - `src/terminal/render.zig`
- Summary:
  - Restores `ghostty_surface_select_cursor_cell` and `ghostty_surface_clear_selection`.
  - Keeps cmux keyboard copy mode working against the refreshed Ghostty base after upstream removed those exports.
  - Exposes exact grid dimensions, asymmetric padding, cursor position, and cursor cell width through `ghostty_surface_grid_metrics`.
  - Resolves viewport cells to canonical glyph coordinates so wide and wrapped glyphs use their actual leading cell and width.
  - Adds tracked character and linewise viewport selection APIs. Ghostty owns selection rendering, reflow, scrolling, and clipboard formatting while cmux moves logical endpoints.
  - Preserves selection mode and direction through snapshots, screen clones, reflow, and renderer caching.
  - Stores the keyboard copy cursor as a tracked screen pin, preserving logical
    cell identity across PTY output, reset, reflow, scrolling, and alternate
    screen transitions.
  - Applies counted glyph movement and scrolling under one terminal lock, then
    returns the authoritative viewport cell and glyph width to the host.
  - Ties keyboard selection ownership to Ghostty's selection activity identity
    so mouse or other foreign selection replacement cannot be mistaken for
    copy-mode state.
  - Bounds clipboard formatting to 2 MiB and preflights selected physical cells
    before decompression, keeping both input work and output size bounded.
  - Returns cursor geometry and effective runtime color in one terminal-state
    snapshot, including OSC overrides, semantic cell colors, inverse video,
    palette colors, and live manual-IO theme changes.
  - Publishes bounded keyboard-copy selections as mixed plain text and styled
    HTML, preserving rich paste targets without returning formatter buffers to
    the Swift host. If HTML exceeds its formatter byte budget, it publishes the
    already-bounded plain text instead of failing the copy.
- Conflict notes:
  - Reconcile the exported C declarations with `src/apprt/embedded.zig` whenever the embedded surface API changes.
  - Keep character-cell canonicalization aligned with wide-cell and wrapped-spacer behavior in `src/terminal/Selection.zig`.
  - Linewise endpoints remain logical row pins. Full-row bounds are derived for rendering and copying, rather than stored in the selection.
  - Keep tracked cursor cleanup generation-safe when alternate screens are
    destroyed, and preserve selection activity checks whenever selection
    ownership changes.

### 7) macos-background-from-layer config flag

- Commits:
  - `ae3cc5d29` (Restore macOS layer background hook)
  - `aa28e1bcb` (Add macos-background-from-layer config flag)
  - `1a01b36d9` (Skip fullscreen bg draw call in layer-background mode)
  - `82e20630b` (Preserve bg images in layer background mode)
  - `465a9a621` (Restore bg-image alpha in layer background mode)
- Files:
  - `src/config/Config.zig`
  - `src/renderer/generic.zig`
- Summary:
  - Adds a `macos-background-from-layer` bool config (default false).
  - When true, sets `bg_color[3] = 0` in the per-frame uniform update so the Metal renderer skips the full-screen background fill.
  - Allows the host app to provide the terminal background via `CALayer.backgroundColor` for instant coverage during view resizes, avoiding alpha double-stacking.
  - Replays the layer-background restore on top of the refreshed Ghostty base so cmux keeps the resize-coverage fix after the upstream sync.

### 8) TerminalStream kitty graphics APC handling

- Commit: `a8e92c9c5` (terminal: add APC handler to stream_terminal)
- Files:
  - `src/terminal/stream_terminal.zig`
- Summary:
  - Wires `.apc_start`, `.apc_put`, and `.apc_end` through the shared APC parser in `TerminalStream`.
  - Restores kitty graphics execution and APC OK/error replies for the non-termio stream path used by cmux/libghostty integrations.

### 9) Config load string C API

- Commit: `f7880c473` (Add config load string C API)
- Files:
  - `include/ghostty.h`
  - `src/config/CApi.zig`
  - `src/config/Config.zig`
- Summary:
  - Adds a C API for loading Ghostty config from an in-memory string.
  - Lets cmux parse generated or override config without materializing a separate config file first.

### 10) Manual embedded IO for libghostty iOS

- Commit: `22fa801f8` (Expose manual embedded IO for iOS)
- PR: https://github.com/manaflow-ai/ghostty/pull/53
- Files:
  - `include/ghostty.h`
  - `src/Surface.zig`
  - `src/apprt/embedded.zig`
  - `src/input.zig`
  - `src/input/text.zig`
  - `src/renderer/Thread.zig`
  - `src/termio.zig`
  - `src/termio/Manual.zig`
  - `src/termio/Termio.zig`
  - `src/termio/backend.zig`
- Summary:
  - Exposes `GHOSTTY_SURFACE_IO_MANUAL`, `io_write_cb`, `ghostty_surface_process_output`,
    `ghostty_surface_text_input`, and `ghostty_surface_render_now` through the embedded C API.
  - Wires the existing manual termio backend into embedded surfaces without taking stale
    xcframework or build-system changes from the old iOS branch.
  - Keeps manual surface writes inline so iOS typing does not wait on the termio thread wakeup path.
  - Comments each fork-only API/runtime hook with its upstream-removal condition.
  - Checked upstream `ghostty-org/ghostty` `4dcb09ada` on May 1, 2026. It does not expose
    equivalent libghostty surface IO selection, write callback, text-input callback,
    render-now C API, or output C API. Upstream already has internal
    `Termio.processOutput`, so prefer an upstream C bridge if one lands.

### 11) Metal renderer preedit row rebuild guard

- Commits:
  - `70b95dada` (Expose unsafe preedit catch-up in renderer rows)
  - `fe972c095` (Bound renderer preedit catch-up to shaped glyphs)
- Files:
  - `src/renderer/generic.zig`
- Summary:
  - Adds a regression test for the row-rebuild path where IME/preedit covers the
    only shaped glyph in a row and the remaining terminal cells are empty.
  - Bounds the shaped glyph cursor before reading from the shaped-cell slice, so
    `GenericRenderer(Metal).rebuildRow` no longer assumes terminal cells and
    shaped glyph cells have one-to-one cardinality.
  - The first commit intentionally preserves the panic so cmux can keep the
    required failing-test-then-fix history for https://github.com/manaflow-ai/cmux/issues/3369.

### 12) URL/path regex bounds for spaced file paths

- Commits:
  - `6e10706a7` (test: cover spaced file path link bounds)
  - `6eed7af92` (fix: bound spaced file path links)
  - `ff6e1260d` (fix: handle dotted spaced path prefixes)
- Files:
  - `src/config/url.zig`
- Summary:
  - Adds coverage for a path with spaces ending in `.mp4` followed by a normal sentence.
  - Routes dotted paths with spaced directory names through the stricter dotted-path branch.
  - Keeps single-space path components such as `Recovered Screen Recordings` while preserving
    the existing double-space stop case.
  - Trims trailing sentence punctuation when more text follows, without breaking dotted paths
    that end at end-of-line.
  - Preserves versioned or dotted path components before the first space, such as
    `/tmp/v1.2 captures/video.mp4`.

### 13) Cmd-click opens links under mouse reporting (alt-screen TUIs)

- Commits (manaflow-ai/ghostty#71, by @doronpr):
  - `1c7613c95` (fix: open terminal links on cmd-click even when mouse reporting is active)
  - `55d154a97` (fix: gate link refresh on effective mouse-reporting state)
- Follow-up commits (manaflow-ai/ghostty#74):
  - `354e3626b` (fix: suppress mouse reporting for the full cmd-clicked link click)
  - `d1dbbec9b` (fix: key cmd-click link suppression on the modifier, not over_link)
- Follow-up commit (manaflow-ai/ghostty#75):
  - `76ead3eae` (fix: also suppress motion reports during a cmd-clicked link drag)
- Follow-up commit (manaflow-ai/ghostty#76):
  - `f24195271` (fix: scope cmd-click link suppression to left button; clear stale hover)
- Follow-up commits (manaflow-ai/ghostty#77):
  - `5998abddd` (fix: latch cmd-click link suppression for the click lifecycle)
  - `59fb750c0` (fix: clear link-click latch unconditionally on left release)
- Follow-up commit (manaflow-ai/ghostty#78):
  - `9f014e98b` (fix: open latched link on release with press-time chord; defer-clear latch)
- Follow-up commit (manaflow-ai/ghostty#79):
  - `df789cd4b` (fix: only open a latched link click that started on a link)
- Files:
  - `src/Surface.zig`
- Summary:
  - Link hover/highlight state was refreshed in `keyCallback`/`cursorPosCallback`
    only when mouse reporting was off, or shift was releasing the mouse from
    capture. Holding the ctrl/super link-activation modifier was not considered,
    so under a mouse-grabbing alt-screen TUI (Claude Code, Codex) `over_link`
    stayed `false`, the link-click branch in `mouseButtonCallback` was skipped,
    and the Cmd-click was reported to the program — which made cmux fall back to
    the OS default browser instead of honoring the configured link-open target.
  - Adds a shared `mouseLinkRefreshAllowed` gate (pure logic in
    `mouseLinkRefreshAllowedState`) that also allows local link handling when the
    ctrl/super modifier is held, using the effective mouse-reporting state
    (`isMouseReporting()`), matching iTerm2 and macOS Terminal. Fixes
    https://github.com/manaflow-ai/cmux/issues/5128 and the original tmux
    reproduction in https://github.com/manaflow-ai/cmux/issues/2896.
  - Follow-up (#74): `mouseButtonCallback` ran the link-open path only on
    release, while the mouse-report path ran for both press and release and only
    broke out for the shift-release case — so a Cmd-click over a link still
    reported the *press* to the program and leaked a half-click to mouse-grabbing
    TUIs. The follow-up breaks out of the report path whenever the ctrl/super
    link chord is held (keyed on the modifier, like the shift-release path, so
    cursor jitter can't leak a press or a release), suppressing the whole click.
  - Follow-up (#75): `cursorPosCallback` still emitted `.motion` reports while a
    button was held during the chord, so a drag during link activation leaked
    button-motion. Mirrors the shift "grab override" for the ctrl/super chord in
    the motion path. Net: the link chord suppresses the whole left click+drag —
    press, release, and motion — consistently.
  - Follow-up (#76): scopes that suppression to the left button (ctrl/super
    right/middle clicks still reach the program, since link activation is
    left-only), and clears a stale link highlight/cursor when the chord is
    released through `cursorPosCallback`'s mods (refresh when `over_link` is set,
    mirroring `keyCallback`'s existing reset branch).
  - Follow-up (#77): latches the suppression decision at left-button press
    (`mouse.link_click_active`) and applies it through the release, instead of
    re-checking the live modifier each event — so releasing ctrl/super before the
    mouse button can't leak the release as a half-click. Ties suppression to the
    click lifecycle (press/drag/release), fully closing the half-click class. The
    latch is cleared unconditionally on left release (independent of
    mouse-reporting state) so it can't go stale.
  - Follow-up (#78): unifies the open and suppression decisions. `linkAtPos`
    uses the latched chord while a click is active and the release attempts
    `processLinks` whenever latched, so releasing the modifier before the button
    still opens the link (instead of swallowing the click); the latch is cleared
    via a function-level `defer` so the early-return link-open path resets it.
  - Follow-up (#79): only opens the latched click when it started on a link
    (`link_press_over_link`), so a chord drag that began off a link and released
    over one is swallowed rather than opening a link the press never targeted.
  - Known limitation (noted by review): the bypass matches the default
    `ctrlOrSuper` chord, which is exactly what both link kinds already require to
    activate (OSC 8 `linkAtPos` and the default url `hover_mods = ctrlOrSuper`); a
    user who reconfigures `link.highlight.hover_mods` to a non-default chord would
    not get the under-mouse-reporting bypass. Out of scope for #5128.

### 14) Embedded surface registry serialization

- Commits:
  - `c9b61a8af` (Add surface registry mutation serialization test)
  - `e5c962a72` (Serialize Ghostty surface registry mutations)
- Files:
  - `src/App.zig`
- Summary:
  - Adds a deterministic regression test for concurrent embedded runtime
    surface registry mutation.
  - Protects the native `App.surfaces` list and `focused_surface` pointer with
    one mutex so an off-main `ghostty_surface_free` cannot overlap the main
    actor `ghostty_surface_new` insertion path.
  - Keeps callbacks such as the quit timer outside the registry mutex to avoid
    re-entrancy through the embedder.
- Conflict notes:
  - Any upstream change to `App.addSurface`, `App.deleteSurface`,
    `App.focusedSurface`, or the embedded surface close path should preserve
    serialization of registry/focus mutation across create and free.

### 15) OSC 133;A prompt starts its own logical line

- Commits:
  - `315d78b99` (test: a prompt after a padded partial line must stay at column 0 across resize)
  - `e1b8bf5f4` (terminal: start an OSC 133;A prompt on its own logical line)
- Files:
  - `src/terminal/Terminal.zig`
  - `src/terminal/Screen.zig`
- Summary:
  - zsh PROMPT_SP pads a partial output line with spaces past the right edge,
    which soft-wraps into the row where the prompt starts. Reflow joined the
    two rows on every resize, so zsh's SIGWINCH redraw from column 0 left
    prompt fragments behind.
  - When OSC 133;A starts a prompt at column 0 of a soft-wrap continuation
    row, `Screen.cursorBreakWrapIntoRow` resets the wrap from the row above.
- Conflict notes:
  - Any upstream change to the `fresh_line_new_prompt` handler or to
    semantic-prompt reflow should keep a prompt at column 0 of its own
    logical line.

### 16) Primary 133;P prompts and wrap padding

- Commits:
  - `f1906ae5a` (test: a 133;P primary prompt after a padded partial line must stay on its own line)
  - `1975783f4` (terminal: start a 133;P primary prompt on its own logical line)
  - `33620abfb` (terminal: drop the padding that forced a wrap before a prompt)
  - `c318e7825` (test: narrow to a width that still fits the cursor)
- Files:
  - `src/terminal/Terminal.zig`
  - `src/terminal/Screen.zig`
- Summary:
  - Ghostty's bash integration marks a ble.sh prompt with `133;P;k=i`, not
    `133;A`. An explicit primary prompt start at column 0 of a soft-wrap
    continuation row now breaks that wrap too.
  - Breaking the wrap also clears the trailing unstyled spaces on the row
    above. They were padding that forced the wrap, and as text they reflowed
    into blank rows where a shell redraw could land.
- Conflict notes:
  - Keep `cursorBreakWrapIntoRow` limited to primary prompts: continuation
    and right prompts must keep their wrap.

An earlier cmux pin was the merged head `34cbf180d`, which merges the surface
registry serialization (`e5c962a72`, section 14, landed on cmux `main` via
branch `issue-5458-surface-registry-lock`) into the Cmd-click link fix line
(`df789cd4b`, section 13) on top of the iOS render bounded-acquire pin
(`f78189ac1`). It is reachable from `manaflow-ai/ghostty` through branch
`issue-5128-alt-screen-link-open`. Published
`xcframework-34cbf180d8917b802d61d9929cfb493594f2ab52-crashsubdir-cmux-crash-v1`
and pinned its archive checksum in `scripts/ghosttykit-checksums.txt`. The
release and checksum pin must be regenerated whenever this commit changes, even
for comment-only amends, because the release tag is keyed by the Ghostty commit
SHA.

## Upstreamed fork changes

### cursor-click-to-move respects OSC 133 click-to-move

- Was local in the fork as `10a585754`.
- Landed upstream as `bb646926f`, so it is no longer carried as a fork-only patch.

### zsh prompt redraw follow-ups

- Were local in the fork as `8ade43ce5`, `0cf559581`, `312c7b23a`, and `404a3f175`.
- Dropped during the March 30, 2026 rebase because newer Ghostty prompt-marking changes on the refreshed base superseded these fork-only zsh redraw patches, so cmux no longer carries them separately.

### initial focus seeding and DECSET 1004 startup behavior

- Was local in the fork as `c19c82bfd`.
- Dropped from the current pinned fork head when cmux removed the corresponding
  app-side initial focus seed and went back to post-create focus sync.

## Merge conflict notes

These files change frequently upstream; be careful when rebasing the fork:

- April 28, 2026, upstream merge:
  - Merged upstream `659019666` into `465a9a621` without textual conflicts.
  - Verified with `CMUX_GHOSTTYKIT_NO_PREBUILT=1 ./scripts/ensure-ghosttykit.sh`.
  - Verified cmux with `./scripts/reload.sh --tag gtyup`.
  - Published `xcframework-d3117e03ea19665bc83a28f7e0428c63937e6140` and pinned
    its archive checksum in `scripts/ghosttykit-checksums.txt`.
  - Merged `d3117e03e` into fork `main` with https://github.com/manaflow-ai/ghostty/pull/48.
  - Package GhosttyKit archives with `COPYFILE_DISABLE=1`; the archive validator rejects
    macOS AppleDouble entries such as `._GhosttyKit.xcframework`.

- April 28, 2026, theme picker restore:
  - Reapplied the section 4 cmux picker hooks on top of `d3117e03e`.
  - Enter in cmux mode must call the same selection-apply path used by keyboard/mouse navigation
    before setting the picker outcome to apply.
  - Verified with `zig build cli-helper -Dapp-runtime=none -Demit-macos-app=false -Demit-xcframework=false -Doptimize=ReleaseFast`.
  - Verified Enter writes `theme = light:0x96f,dark:0x96f` in a PTY temp-config run.
  - Published `xcframework-04ec69173f8f5ac5a2568afca0faf8e4a74b2dc2` and pinned
    its archive checksum in `scripts/ghosttykit-checksums.txt`.

- April 30, 2026, theme picker search Enter:
  - Search-mode Enter in cmux mode must apply the current filtered selection and exit with
    outcome `apply`.
  - Escape still leaves search mode, and stock Ghostty search Enter still returns to normal mode.
  - Verified with `./scripts/reload.sh --tag thmenter`.
  - Published `xcframework-4265d34282ce2023c27da851c454dabe6cdc76ce` and pinned
    its archive checksum in `scripts/ghosttykit-checksums.txt`.

- May 1, 2026, manual embedded IO for libghostty iOS:
  - Added only the manual embedded IO API/runtime pieces on top of fork `main` `495316732`.
  - Avoided old iOS branch `.gitignore`, package, and xcframework build-system changes.
  - Checked upstream `ghostty-org/ghostty` `4dcb09ada`; no equivalent public libghostty
    surface IO API exists yet.
  - Added comments to the fork-only hunks stating that they should be deleted in favor of
    an upstream implementation when one exists.
  - Verified with `zig build test`.
  - Verified the universal macOS plus iOS xcframework path with
    `CMUX_GHOSTTYKIT_NO_PREBUILT=1 ./scripts/ensure-ghosttykit.sh`.
  - Published `xcframework-22fa801f88f96fa842e54ecce6c34a5d36003d19` and pinned
    its archive checksum in `scripts/ghosttykit-checksums.txt`.
  - Merged https://github.com/manaflow-ai/ghostty/pull/53 so the submodule SHA is
    reachable from fork `main`.

- `src/terminal/osc.zig`
  - OSC dispatch logic moves often. Re-check the integration points for the OSC 99 parser and keep
    the newer `capture`/`captureTrailing()` API usage intact.

- `src/terminal/osc/parsers.zig`
  - Ensure `kitty_notification` stays imported after upstream parser reorganizations.

- `src/cli/list_themes.zig`
  - cmux now relies on the upstream picker UI plus local env-driven hooks for live preview and restore.
    If upstream reorganizes the preview loop or key handling, re-check the cmux mode path and keep the
    stock Ghostty behavior unchanged when the cmux env vars are absent.
  - The April 28, 2026 restore requires Enter in cmux mode to call the same selection-apply path
    used by keyboard/mouse navigation before setting the picker outcome to apply.
  - The April 30, 2026 follow-up requires the same behavior from search mode, while preserving Escape
    as the search cancel path.

- `build.zig`
  - Upstream's new wasm/libghostty work touched the same build graph. Keep the cmux-only `cli-helper`
    step wired in without regressing the upstream `lib-vt` or wasm build paths.

- `src/main_ghostty.zig`
  - The April 28, 2026 restore only conflicted on stdout writer API usage. Keep the current
    `std.fs.File.stdout().writer(&buf)` API plus explicit flush.

- `include/ghostty.h`, `src/Surface.zig`, `src/apprt/embedded.zig`
  - Upstream removed cmux-used selection exports. Preserve the re-exported
    `ghostty_surface_select_cursor_cell` and `ghostty_surface_clear_selection` functions.

- `src/renderer/generic.zig`
  - The `macos-background-from-layer` check sits next to the glass-style check in `updateFrame`.
    If upstream refactors the bg_color uniform update or the glass conditional, re-check that both
    paths still zero out `bg_color[3]` correctly.

- `src/Surface.zig`, `src/apprt/embedded.zig`, `macos/Sources/Ghostty/Surface View/SurfaceView.swift`
  - The initial `focused` plumbing has to stay aligned across the C config, embedded runtime surface,
    and macOS wrapper. If upstream refactors surface creation or post-create focus sync, re-check that
    background panes can start unfocused without synthesizing a focus-loss transition during creation.

- `src/Surface.zig` (modifier tracking)
  - `modsChanged` and the key callback's link-highlight gate must compare binding mods against
    binding mods (stored mouse mods are binding-only). cmux sends sided modifier bits on key
    events for `macos-option-as-alt = left|right`; comparing raw mods re-dirties the screen and
    re-runs the link refresh on every event while a sided or lock modifier is held. If upstream
    refactors modifier tracking, keep the binding-normalized comparison.

- `src/termio/stream_handler.zig`
  - Keep DECSET 1004 enablement side-effect free. xterm-compatible focus reporting should only emit
    `CSI I` / `CSI O` on actual focus transitions, not immediately when the mode is enabled.

- `src/terminal/stream_terminal.zig`
  - Keep the APC handler wired into `.apc_start`, `.apc_put`, `.apc_end`, and preserve the
    `apcEnd()` response path so kitty graphics still reach `Terminal.kittyGraphics()` and reply via
    `write_pty`.

If you resolve a conflict, update this doc with what changed.
