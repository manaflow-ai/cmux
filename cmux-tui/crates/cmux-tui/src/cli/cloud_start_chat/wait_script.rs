//! The scripts one `cloud exec` runs to wait on a Cloud chat's turn ([`turn_wait_script`]), and how its answer says
//! the start wait ran ([`waited_for_start`]).

use super::{Sections, shell_quote};

/// One wait for the turn a send started, inside one `cloud exec` (after [`GUEST_PRELUDE`](super::GUEST_PRELUDE)), in at most `slice`
/// seconds, then its `@@history` and `@@last`.
///
/// `acp wait` resolves at once while the session is `ready`, and a `--no-wait` send returns before its turn
/// starts (its delivery runs in the daemon's background), so a plain wait right after the send answered the turn
/// before it. Until a read showed the sent turn (`seen`), the script first blocks on `acp wait --until running`,
/// which resolves when the session's next turn is accepted, then waits for its end in what is left of `slice`.
/// That first wait's output (`@@started`: a status line when it resolved) and exit (`@@startedexit`) tell
/// [`waited_for_start`] whether the machine's CLI serves it; an older one refuses `--until running` at once and
/// the caller falls back to pausing between reads. Each `acp wait` blocks on the daemon's events, never a poll.
///
/// `after`: the newest turn before the send. A turn after it may have run whole before this read (a short reply,
/// a link wait that gave up late): `--until running` would then block its whole slice on a turn that already
/// ended (production 2026-12-04: every `cmux chat --on vm --wait` answered its reply 22.7 s after the turn
/// ended, cmux#73990). So the script reads the history first and skips the start wait when it already shows one.
pub(in crate::cli) fn turn_wait_script(
    session: &str,
    slice: u64,
    seen: bool,
    after: u64,
) -> String {
    if seen {
        turn_end_script(session, &slice.to_string())
    } else {
        format!(
            "e=$(( $(date +%s) + {slice} )); {}",
            start_then_end_script(session, &slice.to_string(), Some(after))
        )
    }
}

/// The send's own wait ([`send_prompt`](super::send_prompt)): [`turn_wait_script`] for a turn not seen yet, ending at the send exec's
/// `$e`, set by its first command, with `$s` the seconds left of it when the wait starts (at least one).
pub(super) fn sent_turn_wait_script(session: &str) -> String {
    // The send ran in this same exec a moment before: its turn cannot have ended before this wait starts.
    start_then_end_script(session, "\"$s\"", None)
}

/// The wait for the sent turn to start in at most `first` seconds, then for its end before `$e`. With `after`
/// (the newest turn before the send), a history that already shows a later turn skips the start wait
/// ([`turn_wait_script`]): `@@started` then says `seen` and `@@startedexit` 0, as a start wait that resolved.
fn start_then_end_script(session: &str, first: &str, after: Option<u64>) -> String {
    let sid = shell_quote(session);
    let wait_start =
        format!("o=$(\"$c\" acp wait {sid} --timeout {first} --until running 2>/dev/null)");
    let wait_start = match after {
        // Any `seq` past `after` in the newest turn (its own is one of them): a nested one only makes this read
        // skip the start wait, and the read after it waits again.
        Some(after) => format!(
            "t=$(\"$c\" acp history {sid} --json -n 1 2>/dev/null | grep -o '\"seq\": *[0-9]*' \
             | grep -o '[0-9]*$' | sort -n | tail -n 1); \
             if [ \"${{t:-0}}\" -gt {after} ]; then o='{session_line} seen'; else {wait_start}; fi",
            session_line = session.replace('\'', ""),
        ),
        None => wait_start,
    };
    format!(
        "{wait_start}; \
         echo \"@@startedexit $?\"; echo @@started; printf '%s\\n' \"$o\" | head -c 512; \
         s=$(( e - $(date +%s) )); [ \"$s\" -ge 1 ] || s=1; {}",
        turn_end_script(session, "\"$s\"")
    )
}

/// The wait for the turn's end in at most `timeout` seconds, then its `@@history` and `@@last`.
fn turn_end_script(session: &str, timeout: &str) -> String {
    let sid = shell_quote(session);
    format!(
        "\"$c\" acp wait {sid} --timeout {timeout} >/dev/null 2>&1; \
         echo \"@@wait $?\"; echo @@history; \"$c\" acp history {sid} --json -n 1 2>&1; \
         echo @@last; \"$c\" acp last {sid} --json 2>&1; echo \"@@lastexit $?\""
    )
}

/// Whether the read's `acp wait --until running` ([`turn_wait_script`]) blocked until a turn was accepted or its
/// own timeout: it printed the session's status line, or exited 3 (timeout). An older CLI that refuses the state
/// exits 2 (a usage error) with nothing on stdout; a read without the step (the turn already seen) has no section.
pub(in crate::cli) fn waited_for_start(polled: &Sections) -> bool {
    let printed = polled.get("started").is_some_and(|out| !out.trim().is_empty());
    printed || polled.get("startedexit").map(|code| code.trim()) == Some("3")
}
