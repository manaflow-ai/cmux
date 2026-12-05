//! The daemon's log line for each creation it refused: a `create-workspace`, `new-workspace`,
//! `new-conversation-tab` or `create-terminal` answered `ok: false`, with its error code and
//! reason. A phone's "Couldn't create a workspace" left nothing on the Mac to say why, and hostd
//! logs only what passes through it (Aziz, 2026-12-04; hostd's half is cmux-mobile-host
//! `creation_log`). Reads and other commands log nothing here.
//!
//! [`line`] is pure; [`log`] writes it to the daemon's stderr log beside its other
//! `cmux-tui:` lines. Only the command, the code and the reason are logged, never the request's
//! own fields (a name, a folder, a prompt).

/// The commands that make something a person sees: their refusal is the "Couldn't create …".
const CREATIONS: &[&str] =
    &["create-workspace", "new-workspace", "new-conversation-tab", "create-terminal"];

/// The longest reason logged: an error is one line, never a dump.
const MAX_REASON: usize = 240;

/// The log line for the refusal of `cmd` (its wire name) with `code` and `reason`, from
/// `client`; none when `cmd` makes nothing.
pub(super) fn line(cmd: &str, client: u64, code: Option<&str>, reason: &str) -> Option<String> {
    if !CREATIONS.contains(&cmd) {
        return None;
    }
    let mut bounded: String = reason
        .chars()
        .take(MAX_REASON)
        .map(|c| if c == '\n' || c == '\r' { ' ' } else { c })
        .collect();
    if reason.chars().nth(MAX_REASON).is_some() {
        bounded.push('…');
    }
    let reason = bounded;
    let code = code.unwrap_or("error");
    Some(format!("cmux-tui: {cmd} refused for client {client}: code={code} reason={reason:?}"))
}

/// Writes the refusal of `cmd` to the daemon's log when it is a creation.
pub(super) fn log(cmd: &str, client: u64, code: Option<&str>, reason: &str) {
    if let Some(line) = line(cmd, client, code, reason) {
        eprintln!("{line}");
    }
}

#[cfg(test)]
#[path = "creation_refusals_tests.rs"]
mod tests;
