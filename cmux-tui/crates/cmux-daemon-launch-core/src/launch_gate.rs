//! The app's launch gate: when the app may start a daemon again after a
//! start failed, and whether a failed start is the person's to act on. One
//! row of the shared recovery table (RFD 0112, "the app and the acpmux daemon
//! heal themselves": a recovery inside its bound draws nothing; only a
//! decision that is the person's is ever a prompt). Both of the app's launch
//! paths run it, one gate per socket: the cmux-tui `server ensure`
//! (`DaemonLauncher`) and the acpmux launcher (`AcpmuxLocalDaemons`).
//!
//! Why (2026-12-06): a dev tool swapped an ad-hoc-signed build over the
//! Team-signed app's `bin/cmux`. The acpmux launcher refused it, as it must,
//! but the app then tried again many times a minute for twelve minutes, in
//! bursts of several a second each time an event reset the reconnect's
//! spacing, and the session daemon's ensure, failing the same way
//! (`server.different_state`), drew "cmux's background service stopped and
//! couldn't start again" with a Restart button that could not fix it, while
//! a daemon answered on the socket. Leo: "this shouldn't show + this
//! shouldn't happen".
//!
//! The rules:
//!
//! - **One launch per socket at a time.** A launch asked for while one runs
//!   joins it ([`Admit::Join`]): it waits for that one to end, then asks
//!   again.
//! - **Exponential backoff.** After the n-th failure in a row the next launch
//!   waits [`backoff_ms`]: 1 s, doubling, capped at [`MAX_RETRY_MS`]. Any
//!   event that wakes a retry loop early waits out the rest, so events never
//!   make a burst.
//! - **Reset on success or on a new executable.** A launch that worked clears
//!   the gate. So does a change of the executable's file identity
//!   ([`FileIdentity`]): a reinstall, an update or a swapped-back file is
//!   tried at once.
//! - **An untrusted executable is tried again only when its file changes**
//!   ([`Admit::Blocked`]): never on a timer, so a refused file costs one
//!   signature check, not one per retry.
//! - **The notice is for the person's decisions only** ([`notice`]). Never
//!   while a daemon answers on the socket; never for a transient failure
//!   (another owner's state, an owner still starting or stopping, a restore,
//!   a timeout); never inside the quiet bound. An untrusted executable says
//!   what fixes it (reinstall or update cmux), never Restart.
//!
//! Nothing here does I/O or reads a clock: the host passes `now_ms` on one
//! monotonic clock and the executable's identity from `stat`.

use serde::{Deserialize, Serialize};

/// The first retry's wait after a failed launch.
pub const FIRST_RETRY_MS: u64 = 1_000;
/// The longest wait between two launches of one socket's daemon.
pub const MAX_RETRY_MS: u64 = 60_000;
/// RFD 0112's one bound for what is drawn: a recovery inside it draws
/// nothing.
pub const QUIET_MS: u64 = 10_000;
/// A failure that is neither transient nor the person's (an unknown one)
/// shows the down notice only after this many failures in a row...
pub const DOWN_FAILED_STARTS: u32 = 3;
/// ...that lasted at least this long (past a restart under heavy load).
pub const DOWN_SUSTAINED_MS: u64 = 120_000;

/// How long the launch after `failed_in_a_row` failures in a row waits: 0
/// before any failure, then 1 s, 2 s, 4 s, ... up to [`MAX_RETRY_MS`].
pub fn backoff_ms(failed_in_a_row: u32) -> u64 {
    if failed_in_a_row == 0 {
        return 0;
    }
    let shift = (failed_in_a_row - 1).min(16);
    FIRST_RETRY_MS.saturating_mul(1u64 << shift).min(MAX_RETRY_MS)
}

/// An executable's file identity, from `stat`: a file put in its place (a
/// swap, an update, a reinstall) has another inode or size or time.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileIdentity {
    #[serde(default)]
    pub dev: u64,
    #[serde(default)]
    pub ino: u64,
    #[serde(default)]
    pub size: u64,
    #[serde(default)]
    pub mtime_ns: i64,
}

/// What a failed launch was, for the gate and the notice.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FailureClass {
    /// Retrying can succeed with nobody's help: another owner holds the
    /// socket or its state, an owner is starting, stopping or restoring, an
    /// answer came late.
    Transient,
    /// The app refused the executable (not signed by the app's team): only a
    /// new file fixes it.
    Untrusted,
    /// The volume under the daemon's state is full: only freeing space fixes
    /// it (the gate still retries, so it starts again once there is space).
    DiskFull,
    /// Anything else.
    Failed,
}

/// The `server ensure` error codes a retry can get past by itself.
const TRANSIENT_CODES: [&str; 9] = [
    "server.different_state",
    "server.different_session",
    "server.unavailable",
    "server.restore_timeout",
    "server.busy",
    "server.wedged",
    "server.stop_restoring",
    "server.in_use",
    "server.wrong_owner",
];

/// The class of a cmux-tui ensure failure: `kind` and `detail` as the app's
/// error reads them (`failure::ErrorInput`), `disk_full` from its check.
pub fn classify_ensure(kind: &str, detail: &str, disk_full: bool) -> FailureClass {
    if disk_full {
        return FailureClass::DiskFull;
    }
    match kind {
        "restore_timeout" | "timed_out" => FailureClass::Transient,
        "launch_failed" | "command" | "other"
            if TRANSIENT_CODES.iter().any(|code| detail.contains(&format!("\"{code}\""))) =>
        {
            FailureClass::Transient
        }
        _ => FailureClass::Failed,
    }
}

/// The class of an acpmux launcher failure (`AcpmuxDaemonLauncher.Failure`).
pub fn classify_acpmux(case: &str) -> FailureClass {
    match case {
        "untrustedExecutable" => FailureClass::Untrusted,
        // The daemon exited before it was ready (often: another client won the
        // lock), or it stalled: the next launch can work.
        "exited" | "noWebSocket" | "timedOut" => FailureClass::Transient,
        _ => FailureClass::Failed,
    }
}

/// One socket's gate.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Gate {
    /// Launches that failed in a row since one worked (or the file changed).
    #[serde(default)]
    pub failed_in_a_row: u32,
    /// No launch before this time (ms).
    #[serde(default)]
    pub next_at_ms: u64,
    /// A launch runs now.
    #[serde(default)]
    pub in_flight: bool,
    /// The last failure's class; none after a launch that worked.
    #[serde(default)]
    pub last: Option<FailureClass>,
    /// The executable the failures were of.
    #[serde(default)]
    pub identity: Option<FileIdentity>,
    /// When the failures in a row began (ms).
    #[serde(default)]
    pub failing_since_ms: Option<u64>,
    /// Launches this gate let through, over its life (for the log and tests).
    #[serde(default)]
    pub launches: u64,
}

/// What a launch asked for now does.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "decision", rename_all = "snake_case")]
pub enum Admit {
    /// Launch now; report its end with [`Gate::end`].
    Go,
    /// A launch runs: wait for it to end, then ask again.
    Join,
    /// Ask again in `wait_ms` (the backoff after a failure).
    Wait {
        #[serde(rename = "waitMs")]
        wait_ms: u64,
    },
    /// The executable was refused as untrusted and has not changed: do not
    /// launch; fail as it did. Ask again when the file changes.
    Blocked,
}

impl Gate {
    /// Clears the failures (a launch worked, or the executable changed).
    fn reset(&mut self) {
        self.failed_in_a_row = 0;
        self.next_at_ms = 0;
        self.last = None;
        self.identity = None;
        self.failing_since_ms = None;
    }

    /// Asks to launch at `now_ms` the executable whose identity is
    /// `identity` (none: unknown, it never resets the gate).
    pub fn admit(&mut self, now_ms: u64, identity: Option<FileIdentity>) -> Admit {
        if self.in_flight {
            return Admit::Join;
        }
        if self.failed_in_a_row > 0
            && identity.is_some()
            && self.identity.is_some()
            && identity != self.identity
        {
            self.reset();
        }
        if self.last == Some(FailureClass::Untrusted) {
            return Admit::Blocked;
        }
        if now_ms < self.next_at_ms {
            return Admit::Wait { wait_ms: self.next_at_ms - now_ms };
        }
        self.in_flight = true;
        self.launches = self.launches.saturating_add(1);
        Admit::Go
    }

    /// The launch [`Admit::Go`] let through ended at `now_ms`: `failure`
    /// none when it worked. `identity` is the executable it ran.
    pub fn end(
        &mut self,
        now_ms: u64,
        failure: Option<FailureClass>,
        identity: Option<FileIdentity>,
    ) {
        self.in_flight = false;
        let Some(class) = failure else {
            self.reset();
            return;
        };
        self.failed_in_a_row = self.failed_in_a_row.saturating_add(1);
        self.failing_since_ms.get_or_insert(now_ms);
        self.last = Some(class);
        self.identity = identity;
        self.next_at_ms = now_ms.saturating_add(backoff_ms(self.failed_in_a_row));
    }

    /// A launch [`Admit::Go`] let through ended with no outcome (cancelled):
    /// the gate is as before it, but free.
    pub fn abandon(&mut self) {
        self.in_flight = false;
    }

    /// A daemon is serving this socket again without this gate's launch (it
    /// came up on its own, or another client started it): the failures end.
    pub fn served(&mut self) {
        if !self.in_flight {
            self.reset();
        }
    }
}

/// What the person sees about the daemon's start.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Notice {
    /// Nothing: no failure, a daemon answers, or cmux is retrying by itself.
    None,
    /// The app refused the daemon's executable: reinstall or update cmux. No
    /// Restart (it cannot fix a file).
    Untrusted,
    /// The disk is full: free some space (cmux starts it again by itself).
    DiskFull,
    /// It stays down for a reason no retry got past: Restart is offered.
    Down,
}

/// What `gate` shows at `now_ms`. `socket_answers`: a daemon accepted a
/// connection on the socket just now (the host probed it).
pub fn notice(gate: &Gate, now_ms: u64, socket_answers: bool) -> Notice {
    if socket_answers {
        return Notice::None;
    }
    let (Some(class), Some(since)) = (gate.last, gate.failing_since_ms) else {
        return Notice::None;
    };
    let failing_ms = now_ms.saturating_sub(since);
    match class {
        FailureClass::Transient => Notice::None,
        FailureClass::DiskFull => Notice::DiskFull,
        FailureClass::Untrusted if failing_ms >= QUIET_MS => Notice::Untrusted,
        FailureClass::Untrusted => Notice::None,
        FailureClass::Failed
            if gate.failed_in_a_row >= DOWN_FAILED_STARTS && failing_ms >= DOWN_SUSTAINED_MS =>
        {
            Notice::Down
        }
        FailureClass::Failed => Notice::None,
    }
}

#[cfg(test)]
#[path = "launch_gate_tests.rs"]
mod tests;
