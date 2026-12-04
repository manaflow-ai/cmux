//! Part of `Hub`; see `hub/mod.rs`. A background task whose command handed its work to something
//! that tells the chat itself (`glaeda-gh land` queues a land, and the land queue's notice says
//! when it merged or stopped) has no news in its end. Its exit-0 end into an idle chat starts no
//! turn: the command says so with a last output line that starts with [`HANDED_OFF`], and the end
//! counts as sent (`bg_output` still reads it). A failed end, and one into a running turn, go as
//! before (`bg_notify.rs`).
//!
//! One lane VM's 24 h of transcripts (2026-11-28): 122 of 1,374 task-end wakes were a land
//! request's end ("requested; the daemon takes it next tick"), each a turn with nothing to do
//! before the land queue's own notice came. Leo: "not getting swamped by our own wake-ups, our
//! own tool calls".

use crate::bg_run;
use std::path::Path;

/// The start of the last output line by which a command says another notice brings its outcome.
pub const HANDED_OFF: &str = "acpmux: handed off:";

/// How much of the output's end is read for the last line.
const TAIL: u64 = 4096;

/// Whether `output`'s last non-empty line starts with [`HANDED_OFF`].
pub(super) fn handed_off(output: &str) -> bool {
    output
        .lines()
        .rev()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .is_some_and(|line| line.starts_with(HANDED_OFF))
}

/// What a dropped end's sent mark holds: it never reached the chat, so it is no earlier end of a
/// loop (`bg_notify::bg_own_end_recently`).
pub(super) const HANDED_OFF_MARK: &[u8] = b"handed-off";

/// Whether task `id`'s end in `dir` is dropped rather than sent: it went well (`ok`), its chat is
/// `idle`, and its output ends with [`HANDED_OFF`].
/// A dropped end is marked sent at `mark`, so no restart owes it.
pub(super) fn drops_end(dir: &Path, id: &str, ok: bool, idle: bool, mark: &Path) -> bool {
    let drops = ok && idle && {
        let read = bg_run::read_output(dir, id, None, TAIL).unwrap_or_default();
        handed_off(&String::from_utf8_lossy(&read.data))
    };
    if drops && let Err(e) = crate::home_fs::write(mark, HANDED_OFF_MARK) {
        tracing::warn!(mark = %mark.display(), "a handed-off task end was not marked: {e}");
    }
    drops
}

#[cfg(all(test, acpmux_tests_hub))]
#[path = "bg_handoff_tests.rs"]
mod tests;
