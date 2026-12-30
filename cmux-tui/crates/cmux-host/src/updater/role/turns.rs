//! The turns an update's restarts cut: the list before them, and the count after.

use super::*;

/// Records acpmux sessions mid-turn before the restarts (usually none;
/// `adopt`/`install` skip the idle wait). If `ls` fails, count stays unknown.
pub(super) fn note_turns_at_restart(paths: &Paths, pending: &Pending) {
    let at_restart = match acpmux(&["--json", "ls"]) {
        Some((true, ls)) => super::super::busy_sessions_in(&ls),
        _ => None,
    };
    let Some(at_restart) = at_restart else {
        return log("the sessions before the restart are unread; turns lost stay uncounted");
    };
    if !at_restart.is_empty() {
        log(&format!("{} session(s) mid-turn at the restart", at_restart.len()));
    }
    let noted = Pending { turns_at_restart: Some(at_restart), ..pending.clone() };
    if let Err(e) = save_pending(paths, &noted) {
        log(&format!("noting the sessions before the restart: {e}"));
    }
}

/// Turns the restarts cut ([`super::super::stop_turns`]); None if a session list is unread.
pub(super) fn count_turns_lost(pending: &Pending) -> Option<u32> {
    use super::super::stop_turns::{LOOK_EVERY, SETTLES_WITHIN, count};
    let at_restart = pending.turns_at_restart.as_ref()?;
    let began = Instant::now();
    let lost = count(at_restart, pending.started_at.saturating_mul(1000), acpmux, || {
        let more = began.elapsed() < SETTLES_WITHIN;
        if more {
            std::thread::sleep(LOOK_EVERY);
        }
        more
    });
    if !at_restart.is_empty() || lost != Some(0) {
        log(&format!("turns lost to the update: {lost:?}, {} on the list", at_restart.len()));
    }
    lost
}
