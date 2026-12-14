//! The fleet's reservation ledger, read the way the reserved-host guard reads it: leo-workspace's
//! `tools/fleet_reservations.py --json`, the one reader `reach`, `reserved_host_guard.py`, `wt`
//! and lane-place share. Besides the registry's dated `reservations` entries (which
//! `placement::held_at` already reads itself), it holds what only the build controller and HQ
//! know: a host's own reservation marker or a lease on it (`host-marker`), a controller pool hold
//! (`controller-hold`) and HQ's owner-only hosts (`owner-only`).
//!
//! 2026-12-13 22:08Z: `cmux agent machine pick` (and `new --machine auto`) chose mac-a while its
//! worker's reservation.json held it for holder@example.com (a fleet lease for iOS proof pairs), and
//! the reserved-host guard refused ssh there: placement read only the registry's dated entries, so
//! the host the guard calls reserved looked free to it. Placement (`placement::lane_hosts`,
//! `placement::held`, `placement::reserved`) now asks this ledger too, so pick, `auto` and a named
//! `--machine` all refuse what the guard refuses, naming the holder.
//!
//! The read: `python3 -I fleet_reservations.py --json` (every active reservation, already
//! resolved to registry machine names), from ws-sync's deployed tools, else a leo-workspace
//! checkout in the home folder; `ACPMUX_RESERVATION_LEDGER` names another reader script (`.py`) or
//! a file holding its JSON, and `0`/`off` turns the read off. With no reader (a machine outside
//! the fleet, a cloud VM) nothing more is held than the registry says, as before. An answer is kept
//! [`TTL`] and refreshed off the caller's thread: a slow controller read (the guard's deadline is
//! 45 s) never stalls a pick, and while a refresh runs, or after one fails, the last answer still
//! holds, as the guard keeps its last cached controller answer. Only a process with no answer yet
//! waits, and only for a bounded time ([`DAEMON_WAIT`], [`CLI_WAIT`]). Holds are facts about now:
//! a question about another time (a fixed-clock test, `--at`) is the registry's alone
//! ([`for_now`]), as `fleet_reservations.py` asks the controller only about now.

use serde_json::Value;
use std::path::PathBuf;
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

/// The environment variable that names the ledger's reader: a `.py` script run as
/// `python3 -I SCRIPT --json`, or a file holding that JSON; `0` or `off`: no ledger.
pub const ENV: &str = "ACPMUX_RESERVATION_LEDGER";

/// How long one answer stands before the next read starts.
pub const TTL: Duration = Duration::from_secs(60);
/// The longest one read may take (the reader's own controller deadline is 45 s).
// timeout: one ledger read is a bounded controller call; a hung read must not stall machine picks.
const READ_TIMEOUT: Duration = Duration::from_secs(60);
/// How long a daemon with no answer yet waits for its first one.
// timeout: the daemon starts picks without the ledger past this; the next read refreshes it.
pub const DAEMON_WAIT: Duration = Duration::from_secs(5);
/// How long a command-line `new --machine HOST` waits for an answer before it starts.
// timeout: a command-line start proceeds without the ledger past this rather than hang.
pub const CLI_WAIT: Duration = Duration::from_secs(30);
/// How far a question's time may be from the clock and still be about now.
const NOW_SLACK_MS: u64 = 5 * 60 * 1000;

/// Where the reader lives, under the home folder, first found first.
const READERS: [&str; 2] = [
    ".local/share/ws-sync/deploy/tools/fleet_reservations.py",
    "Projects/leo-workspace/tools/fleet_reservations.py",
];

/// One active reservation: the machines it holds (`placement::canonical`), whom for, until when.
#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    pub hosts: Vec<String>,
    pub owner: String,
    pub until: Option<String>,
    pub id: String,
    pub why: String,
}

impl Entry {
    /// Why this reservation keeps its host from new work, holder first.
    pub fn line(&self) -> String {
        let until = self.until.as_deref().unwrap_or("released by hand");
        let why = self.why.trim();
        if why.is_empty() {
            format!("reserved for {} until {} ({})", self.owner, until, self.id)
        } else {
            format!("reserved for {} until {} ({}: {})", self.owner, until, self.id, why)
        }
    }

    fn lapsed(&self, now_ms: u64) -> bool {
        self.until
            .as_deref()
            .and_then(crate::clock_text::rfc3339_ms)
            .is_some_and(|until| until < now_ms)
    }
}

/// Every reservation the guard's reader called active when it was read.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Ledger {
    entries: Vec<Entry>,
}

impl Ledger {
    /// The ledger in `fleet_reservations.py --json`'s answer: a list of `{host, machine,
    /// reserved, reservation: {id, owner, until, why, held, kind}}`. `None`: not that shape (a
    /// failed or partial read, which never says "nothing is reserved").
    pub fn parse(rows: &Value) -> Option<Ledger> {
        let rows = rows.as_array()?;
        let mut entries = Vec::new();
        for row in rows {
            let row = row.as_object()?;
            if row.get("reserved").and_then(Value::as_bool) == Some(false) {
                continue;
            }
            let Some(r) = row.get("reservation").filter(|r| r.is_object()) else { continue };
            let text = |v: Option<&Value>| {
                v.and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
            };
            let mut hosts: Vec<String> = ["host", "machine"]
                .iter()
                .filter_map(|k| text(row.get(*k)))
                .map(|h| crate::placement::canonical(&h))
                .collect();
            hosts.dedup();
            if hosts.is_empty() {
                return None;
            }
            entries.push(Entry {
                hosts,
                owner: text(r.get("owner")).unwrap_or_else(|| "someone".into()),
                until: text(r.get("until")),
                id: text(r.get("id")).unwrap_or_else(|| "a reservation".into()),
                why: text(r.get("why")).or_else(|| text(r.get("held"))).unwrap_or_default(),
            });
        }
        Some(Ledger { entries })
    }

    /// The reservation holding any of `names` (a machine's names, `placement::canonical`) at
    /// `now_ms`, if one does.
    pub fn entry(&self, names: &[String], now_ms: u64) -> Option<&Entry> {
        self.entries.iter().find(|e| !e.lapsed(now_ms) && e.hosts.iter().any(|h| names.contains(h)))
    }

    /// Why any of `names` is reserved at `now_ms` ([`Entry::line`]).
    pub fn held(&self, names: &[String], now_ms: u64) -> Option<String> {
        self.entry(names, now_ms).map(Entry::line)
    }
}

/// Where the ledger comes from.
#[derive(Clone, Debug, PartialEq)]
enum Source {
    Script(PathBuf),
    File(PathBuf),
}

fn source() -> Option<Source> {
    if cfg!(test) && std::env::var_os(ENV).is_none() {
        return None; // a test never reads this machine's real ledger; it sets one (`set_for_test`)
    }
    match std::env::var_os(ENV) {
        Some(v) if v == "0" || v == "off" => None,
        Some(v) if !v.is_empty() => {
            let path = PathBuf::from(v);
            Some(if path.extension().is_some_and(|e| e == "py") {
                Source::Script(path)
            } else {
                Source::File(path)
            })
        }
        _ => {
            let home = dirs::home_dir()?;
            READERS.iter().map(|p| home.join(p)).find(|p| p.is_file()).map(Source::Script)
        }
    }
}

fn python() -> &'static str {
    if std::path::Path::new("/usr/bin/python3").is_file() { "/usr/bin/python3" } else { "python3" }
}

/// One read of `source`, bounded by [`READ_TIMEOUT`]. `None`: it failed or answered no ledger.
fn read(source: &Source) -> Option<Ledger> {
    let bytes = match source {
        Source::File(path) => std::fs::read(path).ok()?,
        Source::Script(path) => {
            let mut cmd = std::process::Command::new(python());
            cmd.arg("-I").arg(path).arg("--json");
            cmd.stdin(std::process::Stdio::null())
                .stdout(std::process::Stdio::piped())
                .stderr(std::process::Stdio::null());
            #[cfg(unix)]
            std::os::unix::process::CommandExt::process_group(&mut cmd, 0);
            let deadline = tokio::time::Instant::now() + READ_TIMEOUT;
            let done = crate::bounded_child::wait(
                cmd.spawn().ok()?,
                None,
                Some(deadline),
                "fleet_reservations.py --json",
            )
            .ok()?;
            // A named host that is reserved exits 1; with none named the answer is the list.
            done.stdout
        }
    };
    Ledger::parse(&serde_json::from_slice(&bytes).ok()?)
}

#[derive(Default)]
struct State {
    ledger: Option<Ledger>,
    read_at: Option<Instant>,
    reading: bool,
}

static STATE: Mutex<State> = Mutex::new(State { ledger: None, read_at: None, reading: false });
static READ: Condvar = Condvar::new();

/// The ledger now: the last answer, refreshed off this thread once it is [`TTL`] old. With no
/// answer yet, waits up to `wait` for the first. `None`: no reader here, or none answered yet.
pub fn load(wait: Duration) -> Option<Ledger> {
    if let Some(l) = test_override() {
        return l;
    }
    let source = source()?;
    let mut state = STATE.lock().unwrap_or_else(|e| e.into_inner());
    let stale = state.read_at.is_none_or(|at| at.elapsed() >= TTL);
    if stale && !state.reading {
        state.reading = true;
        let spawned =
            std::thread::Builder::new().name("reservation-ledger".into()).spawn(move || {
                let ledger = read(&source);
                let mut state = STATE.lock().unwrap_or_else(|e| e.into_inner());
                // A failed read keeps the last answer (it still holds) and waits TTL to try again.
                if ledger.is_some() {
                    state.ledger = ledger;
                }
                state.read_at = Some(Instant::now());
                state.reading = false;
                READ.notify_all();
            });
        if spawned.is_err() {
            state.reading = false;
            state.read_at = Some(Instant::now());
        }
    }
    if state.ledger.is_none() && state.reading {
        let started = Instant::now();
        while state.reading && started.elapsed() < wait {
            let left = wait.saturating_sub(started.elapsed());
            state = READ.wait_timeout(state, left).unwrap_or_else(|e| e.into_inner()).0;
        }
    }
    state.ledger.clone()
}

/// [`load`] for a question about `now_ms`: `None` unless that is about now, since the ledger
/// says what is reserved now, not at another time.
pub fn for_now(now_ms: u64, wait: Duration) -> Option<Ledger> {
    let clock = crate::store::now_ms();
    (clock.abs_diff(now_ms) <= NOW_SLACK_MS).then(|| load(wait)).flatten()
}

#[cfg(test)]
thread_local! {
    /// The ledger a test's thread reads instead (`set_for_test`): `Some(None)` reads none.
    static TEST_LEDGER: std::cell::RefCell<Option<Option<Ledger>>> =
        const { std::cell::RefCell::new(None) };
}

/// Make this test thread's placement read `ledger` as the guard's ledger.
#[cfg(test)]
pub fn set_for_test(ledger: Option<Ledger>) {
    TEST_LEDGER.with(|t| *t.borrow_mut() = Some(ledger));
}

#[cfg(test)]
fn test_override() -> Option<Option<Ledger>> {
    TEST_LEDGER.with(|t| t.borrow().clone())
}

#[cfg(not(test))]
fn test_override() -> Option<Option<Ledger>> {
    None
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "reservation_ledger_tests.rs"]
mod tests;
