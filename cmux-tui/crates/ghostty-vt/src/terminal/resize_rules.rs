//! The resize rules that every terminal of this crate turns on before it
//! holds anything. An owner and its mirrors all start here, so they apply
//! the same rules to the same bytes and resizes.

use super::*;

/// Turns the rules on for `raw`, a terminal that `Terminal::new` just made.
pub(super) fn configure(raw: sys::GhosttyTerminal) -> Result<()> {
    let on = true;
    // A resize's prompt clear (OSC 133 redraw=1) waits for the shell's
    // next byte and runs only if the grid then differs from the grid
    // the shell drew at. A bounce (34 -> 35 -> 34 columns) whose
    // SIGWINCHes the shell reads as one keeps its prompt: zsh redraws
    // nothing for an unchanged size, so an immediate clear left a new
    // pane empty (close-then-type P0).
    check(unsafe {
        sys::ghostty_terminal_set(
            raw,
            sys::GHOSTTY_TERMINAL_OPT_PROMPT_REDRAW_WAITS_FOR_SHELL,
            (&on as *const bool).cast(),
        )
    })?;
    // A program that draws its whole picture on the primary screen, parks
    // the cursor above the picture's end (an input line with status rows
    // below it) and repaints only the visible rows after a resize counts on
    // every row above them being in scrollback. With this, a change of the
    // row count keeps the picture's end at the bottom: fewer rows send the
    // top rows to scrollback (the picture's blank last row is not trimmed
    // first), more rows bring them back. Without it each shrink dropped one
    // row of the picture for good and each grow left rows both on the
    // screen and in scrollback.
    //
    // The pull of a grow stops at the last shell prompt row (OSC 133). A
    // terminal built again from a replay has no such row until the next
    // prompt, and pulls as upstream does with the cursor on the last row.
    //
    // The same option covers a change of the column count, once the program
    // showed that it repaints from the top row (a whole picture after a
    // resize that reached row 0): each row of the screen then stays one row,
    // cut at a narrower width, and the program's repaint lays it out again.
    // Without it each narrower width wrapped the wide rows, the top rows of
    // the picture became scrollback, and the repaint showed them again (one
    // more copy per width step). The terminal learns this from the bytes it
    // parses; a shell prompt (OSC 133) ends it.
    check(unsafe {
        sys::ghostty_terminal_set(
            raw,
            sys::GHOSTTY_TERMINAL_OPT_RESIZE_ANCHORS_FRAME_BOTTOM,
            (&on as *const bool).cast(),
        )
    })
}
