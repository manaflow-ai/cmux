//! The terminal identity a coding agent started from a cmux terminal sees.
//!
//! A cmux terminal says `TERM_PROGRAM=cmux` (`cmux_pty::TERMINAL_IDENTITY`).
//! Claude Code and Codex know no `cmux` terminal: they key desktop
//! notifications (OSC 777 / OSC 9), hyperlinks, the progress bar and their
//! Ghostty quirks on `TERM_PROGRAM=ghostty`, and cmux's `TERM` is
//! `xterm-256color` by default, so `TERM=xterm-ghostty` does not name Ghostty
//! for them either. The `claude` and `codex` wrappers therefore start the agent
//! with the Ghostty identity it was tuned for, without `TERM_PROGRAM_VERSION`:
//! a Ghostty version turns their copy-on-select drag fallback off, and cmux
//! forwards a full-screen TUI's mouse reports instead of Ghostty's native
//! selection (cmux#22585).

use std::ffi::OsString;

/// One change to the agent's environment.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum IdentityEdit {
    Set(&'static str, &'static str),
    Remove(&'static str),
}

/// The edits for an agent whose launching environment reads `getenv`:
/// none outside a cmux terminal.
pub(crate) fn agent_identity_edits(getenv: impl Fn(&str) -> Option<OsString>) -> Vec<IdentityEdit> {
    if getenv("TERM_PROGRAM").is_none_or(|program| program != "cmux") {
        return Vec::new();
    }
    vec![IdentityEdit::Set("TERM_PROGRAM", "ghostty"), IdentityEdit::Remove("TERM_PROGRAM_VERSION")]
}

/// Hands [`agent_identity_edits`] for this process's environment to the
/// agent's launch command: `set(key, Some(value))` sets a key,
/// `set(key, None)` removes it.
pub(crate) fn apply(mut set: impl FnMut(&'static str, Option<&'static str>)) {
    for edit in agent_identity_edits(|key| std::env::var_os(key)) {
        match edit {
            IdentityEdit::Set(key, value) => set(key, Some(value)),
            IdentityEdit::Remove(key) => set(key, None),
        }
    }
}

/// The path of the terminal the agent starts on, for its hooks: Claude Code
/// runs a hook in a new session, with no controlling terminal, so the hook
/// cannot open `/dev/tty` to send the agent's OSC 7577 report
/// (docs/program-resume.md); it opens this path instead (cmux-tui-hook
/// `session_ledger.rs` reads the same name).
pub(crate) const AGENT_TTY_ENV: &str = "CMUX_TUI_AGENT_TTY";

/// The terminal this wrapper runs on (its stdin, else its stderr), set only
/// in a pane that gave an OSC 7577 token: the terminal the agent will hold.
pub(crate) fn agent_tty() -> Option<OsString> {
    std::env::var_os("OSC7577_TOKEN")?;
    #[cfg(unix)]
    for fd in [0, 2] {
        use std::os::unix::ffi::OsStrExt as _;
        let mut buffer = [0 as libc::c_char; 256];
        // SAFETY: `buffer` is writable for its length; a closed or non-tty
        // fd makes ttyname_r fail without writing.
        if unsafe { libc::ttyname_r(fd, buffer.as_mut_ptr(), buffer.len()) } == 0 {
            // SAFETY: ttyname_r wrote a NUL-terminated name into `buffer`.
            let name = unsafe { std::ffi::CStr::from_ptr(buffer.as_ptr()) };
            return Some(std::ffi::OsStr::from_bytes(name.to_bytes()).to_os_string());
        }
    }
    None
}

#[cfg(test)]
#[path = "agent_terminal_identity_tests.rs"]
mod tests;
