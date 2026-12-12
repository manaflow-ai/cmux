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
            start_then_end_script(session, &slice.to_string(), &after.to_string())
        )
    }
}

/// The longest the send's own exec waits for its turn to start ([`sent_turn_wait_script`]). A sent turn is accepted
/// (its row's `turn` set, which resolves `--until running`) within moments of the send; one refused before its
/// agent starts ends in the same moments, and may end between the history read and the start wait's subscription,
/// where `--until running` never resolves (the chat reads `disconnected`, with no turn). Past this bound the exec
/// goes on to the end wait, which a failed turn's chat answers at once, and its `@@history` shows the failure.
pub(super) const SENT_START_SECONDS: u64 = 3;

/// The history before the send, printed as its section and kept in `$h` for the send's own wait
/// ([`sent_turn_wait_script`]), which tells the sent turn from it.
pub(super) fn read_before(session: &str) -> String {
    format!(
        "h=$(\"$c\" acp history {} --json -n 1 2>&1); printf '%s\\n' \"$h\";",
        shell_quote(session)
    )
}

/// The send exec's `@@{before}` section ([`read_before`]), or nothing. `steps` has just created this chat when
/// `one_exec` is false, so its turn baseline is known to be zero: no Cloud exec reads an empty history before the
/// first prompt. A send to a running chat keeps the read, since its prior turn sequence tells this send's reply from
/// an older one.
pub(super) fn baseline_read(one_exec: bool, before: &str, session: &str) -> String {
    if one_exec { format!("echo @@{before}; {} ", read_before(session)) } else { String::new() }
}

/// The send's own wait ([`send_prompt`](super::send_prompt)): [`turn_wait_script`] for a turn not seen yet, ending at the send exec's
/// `$e`, set by its first command, with `$s` the seconds left of it when the wait starts (at least one), and `$h`
/// the history the exec read before the send.
///
/// The sent turn can end before this wait starts: a turn refused before its agent starts (a keeper that refused
/// its sandbox, `-32000`) ends 0 to 0.1 s after the send, and `--until running` then blocked the whole slice on a
/// turn that had already failed (2026-12-04: a send to a chat just moved to Cloud answered its failure after
/// 23.4 s). So the start wait is skipped when the history already shows a record past the one before the send, as
/// [`turn_wait_script`]'s is, and is bounded by [`SENT_START_SECONDS`] for a turn that fails in between.
pub(super) fn sent_turn_wait_script(session: &str) -> String {
    format!(
        "b=$(printf '%s\\n' \"$h\" | {NEWEST_SEQ}); f=$s; [ \"$f\" -le {SENT_START_SECONDS} ] || f={SENT_START_SECONDS}; {}",
        start_then_end_script(session, "\"$f\"", "\"${b:-0}\"")
    )
}

/// The newest `seq` of an `acp history --json` on stdin (nested ones among them), or nothing.
const NEWEST_SEQ: &str = "grep -o '\"seq\": *[0-9]*' | grep -o '[0-9]*$' | sort -n | tail -n 1";

/// The wait for the sent turn to start in at most `first` seconds, then for its end before `$e`. `after` (a shell
/// word: the newest record before the send): a history that already shows a later one skips the start wait
/// ([`turn_wait_script`]): `@@started` then says `seen` and `@@startedexit` 0, as a start wait that resolved.
fn start_then_end_script(session: &str, first: &str, after: &str) -> String {
    let sid = shell_quote(session);
    let wait_start =
        format!("o=$(\"$c\" acp wait {sid} --timeout {first} --until running 2>/dev/null)");
    // Any `seq` past `after` in the newest turn (its own is one of them): a nested one only makes this read
    // skip the start wait, and the read after it waits again.
    let wait_start = format!(
        "t=$(\"$c\" acp history {sid} --json -n 1 2>/dev/null | {NEWEST_SEQ}); \
         if [ \"${{t:-0}}\" -gt {after} ]; then o='{session_line} seen'; else {wait_start}; fi",
        session_line = session.replace('\'', ""),
    );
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
