//! How a resize treats the prompt the cursor is at (OSC 133 marks).

use super::*;

/// Sets a new terminal's prompt options (libghostty-vt options 1027 and
/// 1028).
///
/// A resize clears the prompt for the shell to redraw, as in the Ghostty
/// app. libghostty-vt starts with it off, for embedders that run shells
/// without the integration, and turns it on only for a `133;A;redraw=1`
/// mark. The daemon injects Ghostty's integration, but a theme that sets
/// PS1 in a precmd hook it keeps last (powerlevel10k) leaves a new pane's
/// first prompt with the line-init fallback marks, which carry no redraw:
/// the resize reflowed that prompt and zsh redrew it at the wrong rows,
/// stacking pieces of it in a narrow pane. Each shell's marks still choose
/// what clears (bash's say redraw=last, its own row), and output or a shell
/// without marks never has its cursor at a prompt, so nothing clears there.
///
/// The clear waits for the shell's next byte and runs only if the grid then
/// differs from the grid the shell drew at. A bounce (34 -> 35 -> 34
/// columns) whose SIGWINCHes the shell reads as one keeps its prompt: zsh
/// redraws nothing for an unchanged size, so an immediate clear left a new
/// pane empty (close-then-type P0). The host and the daemon's mirror get
/// the same bytes and resizes, so both stay the same.
pub(super) fn configure(raw: sys::GhosttyTerminal) -> Result<()> {
    let on = true;
    for option in [
        sys::GHOSTTY_TERMINAL_OPT_SHELL_REDRAWS_PROMPT,
        sys::GHOSTTY_TERMINAL_OPT_PROMPT_REDRAW_WAITS_FOR_SHELL,
    ] {
        check(unsafe { sys::ghostty_terminal_set(raw, option, (&on as *const bool).cast()) })?;
    }
    Ok(())
}
