//! `cmux host update install` waits for a running answer.
//!
//! The machine's own updates flip only while no session is mid-turn. An install ordered by a
//! person restarted acpmux at once: on a staging machine (2026-12-26) three of three installs
//! closed the open connection 12 to 14 words into a 40-word answer. The answer itself went on
//! and was stored whole, but the open chat showed an error. So an install waits as well, up to
//! [`WAIT_FOR_ANSWERS`], and says so. Past that it installs, since a person asked for it, and
//! says first that it cuts the connection.

use std::time::Duration;

/// How long an install waits for running answers. The app allows 25 minutes for the whole step.
pub const WAIT_FOR_ANSWERS: Duration = Duration::from_secs(120);
/// Between two looks.
pub const LOOK_EVERY: Duration = Duration::from_secs(2);

/// Returns once no session is `busy`, or when `again` (one wait, false past the bound) says to
/// go on; `say` gets a line when the wait starts and one when it ends with an answer still
/// running. A look that fails holds nothing: an install is also how such a machine is repaired.
pub fn wait_for_answers(
    mut busy: impl FnMut() -> Result<Vec<String>, String>,
    mut again: impl FnMut() -> bool,
    mut say: impl FnMut(&str),
) {
    let mut waiting = false;
    loop {
        let running = match busy() {
            Ok(running) if !running.is_empty() => running.len(),
            Ok(_) => return,
            Err(why) => {
                return say(&format!("install: the sessions can't be read ({why}); no wait"));
            }
        };
        if !waiting {
            waiting = true;
            say(&format!(
                "install: {running} session(s) mid-turn; waiting up to {} s for the answer",
                WAIT_FOR_ANSWERS.as_secs()
            ));
        }
        if !again() {
            return say(&format!(
                "install: {running} session(s) still mid-turn; the restart now closes their open \
                 connections, and the answers go on"
            ));
        }
    }
}

#[cfg(test)]
#[path = "install_wait_tests.rs"]
mod install_wait_tests;
