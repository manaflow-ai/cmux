//! Sync progress in the move's status: how much of what the move carries to the target has gone.
//! Leo, 2026-12-01: "sync progress shown in the move status / we ought to do that as the
//! bridging steps i think it should be able to go faster end to end".
//!
//! A step that sends bytes to the target (the folder's files, a checkout's bundle) calls
//! [`begin`] with their size and [`end`] when they are there; the ssh exec counts what it has
//! handed to ssh (`hosts::STDIN_SENT`). The line every `waiting` step prints every few seconds
//! appends [`suffix`]: `, sending the folder's files 12.0 of 48.0 MB (25%)`. The counting and the
//! words are here; the step only says what it sends.

use std::sync::Mutex;
use std::sync::atomic::Ordering::Relaxed;

/// What is being sent, its size, and what the counter read when it began.
static SENDING: Mutex<Option<(&'static str, u64, u64)>> = Mutex::new(None);

/// `what` (`the folder's files`) of `total` bytes is about to go to the target.
pub(super) fn begin(what: &'static str, total: u64) {
    let base = crate::cli::hosts::STDIN_SENT.load(Relaxed);
    *SENDING.lock().unwrap_or_else(|e| e.into_inner()) = Some((what, total, base));
}

/// What was being sent is there (or the send failed).
pub(super) fn end() {
    *SENDING.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

/// `, sending WHAT DONE of TOTAL (N%)` while something is being sent, else empty.
pub(super) fn suffix() -> String {
    let sending = *SENDING.lock().unwrap_or_else(|e| e.into_inner());
    sending.map_or_else(String::new, |(what, total, base)| {
        let done = crate::cli::hosts::STDIN_SENT.load(Relaxed).saturating_sub(base).min(total);
        text(what, done, total)
    })
}

/// The words for `done` of `total` bytes of `what`.
fn text(what: &str, done: u64, total: u64) -> String {
    let percent = if total == 0 { 100 } else { done * 100 / total };
    format!(", sending {what} {} of {} ({percent}%)", tenths(done), megabytes(total))
}

/// `12.0 MB`: bytes in megabytes (1 MB = 10^6), one decimal.
pub(super) fn megabytes(bytes: u64) -> String {
    format!("{} MB", tenths(bytes))
}

/// `12.0`: bytes in megabytes, one decimal, no unit.
fn tenths(bytes: u64) -> String {
    format!("{}.{}", bytes / 1_000_000, bytes % 1_000_000 / 100_000)
}

#[cfg(all(test, acpmux_tests_cli))]
mod tests {
    use super::*;

    #[test]
    fn the_words_say_done_of_total() {
        assert_eq!(
            text("the folder's files", 12_000_000, 48_000_000),
            ", sending the folder's files 12.0 of 48.0 MB (25%)"
        );
        assert_eq!(text("x", 0, 0), ", sending x 0.0 of 0.0 MB (100%)");
    }

    #[test]
    fn a_send_shows_until_it_ends() {
        begin("the files", 1_000_000);
        crate::cli::hosts::STDIN_SENT.fetch_add(500_000, Relaxed);
        assert_eq!(suffix(), ", sending the files 0.5 of 1.0 MB (50%)");
        crate::cli::hosts::STDIN_SENT.fetch_add(900_000, Relaxed);
        assert!(suffix().ends_with("1.0 of 1.0 MB (100%)"), "never past its total: {}", suffix());
        end();
        assert_eq!(suffix(), "");
    }
}
