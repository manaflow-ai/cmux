# iOS terminal: golden behavior (the Mac's terminal, restored on the phone)

Leo, 2026-11-29: "well ios terminal still doesnt look restored". Leo, 2026-11-30: "the phone got the resized like 59
or whatever 72 38 39 32 etc thing from the mac and then the mac itself was feeding that representation to the
phone".

This page records the behavior the iPhone terminal had and must keep: the old behavior, written down as a spec, so a
terminal change that loses it fails a check before it lands, not on Leo's phone.

## The rules

1. **The phone's terminal is the Mac's terminal.** Its grid is the Mac terminal's grid, rows and columns (72x38 on
   the Mac is 72x38 on the phone). The phone never re-wraps the Mac's lines at its own width and never claims a
   size of its own; it fits the Mac's grid to its screen.
2. **Cell for cell.** Every row shows the same text, the same resolved colors (16, 256 and true color, the
   program's OSC 4/10/11 overrides) and the same attributes (bold, dim, reverse, underline). A wide glyph or emoji
   spans the same cells.
3. **The same default colors.** The phone's terminal background and foreground are the Mac terminal's.
4. **Restored, then live.** Opening a terminal on the phone restores the Mac's screen from its snapshot (GHOSTSNP
   READY): the primary screen with its bottom rows after a busy scrollback, the alternate screen of a full-screen
   app, and an escape sequence left unfinished at the cut. The live bytes after the restore keep the two equal.
5. **The Mac's size changes reach the phone as the Mac's size.** When the Mac's grid changes (59x38, 72x39,
   32x20), the phone shows the Mac's new grid.
6. **Scroll is the Mac's scroll.** In a full-screen app a one-row drag on the phone scrolls the Mac's terminal by
   exactly one row, and the phone then shows the Mac's screen cell for cell.

## The checks

| Rule | Fast gate (every change to terminal code) | On a real Mac and simulator |
| --- | --- | --- |
| 1 grid | `phone_mac_grid_parity.rs`: `the_phone_keeps_the_macs_columns_and_never_rewraps` | `ios_grid_parity.py` row `size` |
| 2 cells | `a_color_shell_screen_restores_cell_for_cell`, `wide_glyphs_and_emoji_span_the_same_cells`, `program_color_overrides_survive_the_restore` | row `cells` |
| 3 defaults | every scenario (`assert_parity`) | row `default colors` |
| 4 restore, live | `a_busy_scrollback_restores_the_bottom_screen`, `a_full_screen_app_on_the_alternate_screen_restores_and_scrolls_one_row`, `an_unfinished_escape_sequence_at_restore_completes_on_the_phone` | the leg's restore of the paired terminal |
| 5 resize | `a_mac_side_resize_after_restore_reaches_the_phone_as_the_macs_new_grid` | row `size` |
| 6 scroll | the alternate-screen scenario's one-row scroll | row `scroll` (three drags up, one down in `less`) |

- **Fast gate.** `cmux-tui/crates/ghostty-vt/tests/phone_mac_grid_parity.rs` (Linux, seconds after the build) and
  `tests/test_ios_grid_parity.py` (the on-device leg's comparison), step `ios-terminal-parity` in
  `ci/steps.d/ios-terminal-parity.toml`. It blocks, and `land_gate = true` runs it on a landing head whose diff
  touches the terminal code: the iOS terminal (`CmuxMobileTerminal`), ghostty-vt and its sys crate, the
  `ghostty-next` gitlink, the terminal projection and sizing crates, render-state's spec, and this page.
- **On device.** `scripts/ci/ios_grid_parity.py`, the pair-e2e leg on a tagged Mac app and a paired simulator: a
  `Pair-E2E-Grid-Parity: 1` trailer on the commit, or `cmux_next_pair_e2e.py --grid-parity`.

## Changing a rule

A rule changes only with Leo's words quoted here, in the same pull request as the test that checks the new rule.
