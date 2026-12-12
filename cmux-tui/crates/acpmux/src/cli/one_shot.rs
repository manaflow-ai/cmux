//! Which commands are one-shot daemon calls, and what that changes: one runtime worker, and the
//! client bound (`client_deadline.rs`).

use crate::cli::command::Command;

/// Worker threads of a one-shot client call (`one_shot`): the call's future runs on the
/// main thread (`block_on`), and the client's reader task needs one worker. Still a multi-thread
/// runtime, so `block_in_place` works.
pub(crate) const ONE_SHOT_WORKERS: usize = 1;

/// Whether `command` is a one-shot call to the daemon: one connect, one hello, a few requests,
/// then exit. Each tokio worker is a thread the kernel must schedule twice more, once to park and
/// once to exit (exit_group waits for every thread), and on a loaded host each waits behind the
/// busy ones: a worker per core cost `acpmux ls` most of its 812 ms p99 at 10 busy loops per core
/// (cmux#51033's duress bench), while the call itself needs one.
pub(crate) fn one_shot(command: &Command) -> bool {
    matches!(
        command,
        Command::Ls(_)
            | Command::Send { .. }
            | Command::Register(_)
            | Command::Status { .. }
            | Command::Info { .. }
            | Command::Last { .. }
            | Command::LastMessage { .. }
            | Command::Pending
    )
}

/// The bound kind of a one-shot call (`client_deadline.rs`): its replies are bounded only
/// when it is a read.
///
/// The GitHub calls (`gh`, `gh-read`, `gh-write`, `gh-merged`, `pr-wait`, `ci`) are bounded the
/// same way as a write: their wait on a lock holder that does not answer ends in the error naming
/// it, and their caller reads its own way (`gh-read --strict`). Their replies stay unbounded (a
/// `pr-wait` waits on purpose). Before, such a call stood as the waiter and replaced a daemon
/// that a loaded host had stalled past the serving bound: a `gh-read` a quota script ran SIGTERMed the serving
/// daemon, and every GUI chat lost its connection (2026-12-06). Replacing a hung holder stays the
/// work of a start (`daemon start`, `daemon restart`, the app's own start).
pub(crate) fn one_shot_kind(command: &Command) -> Option<crate::client_deadline::Kind> {
    use crate::client_deadline::Kind;
    match command {
        Command::Send { .. } | Command::Register(_) => Some(Kind::Write),
        Command::Gh { .. }
        | Command::GhRead(_)
        | Command::GhWrite(_)
        | Command::GhMerged(_)
        | Command::PrWait(_)
        | Command::Ci(_) => Some(Kind::Write),
        c if one_shot(c) => Some(Kind::Read),
        _ => None,
    }
}

/// The worker count a parsed command runs with: the word rule (`runtime_workers`) first, then one
/// worker for a one-shot call, else None (tokio's default, one per core).
pub(crate) fn workers_for(word_rule: Option<usize>, command: Option<&Command>) -> Option<usize> {
    word_rule.or_else(|| command.filter(|c| one_shot(c)).map(|_| ONE_SHOT_WORKERS))
}
