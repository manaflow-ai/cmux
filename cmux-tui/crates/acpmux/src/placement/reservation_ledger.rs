//! Machine reservations acpmux reads from its own home: `reservations.json` lists machines
//! reserved for someone (who, until when, why), and placement treats each as held, so
//! `acpmux machine pick`, `new --machine auto` and the daemon's placer pass it over, and a named
//! `new --machine HOST` on it is refused unless `--reserved-ok` says the holder agreed.
//!
//! Whoever reserves a machine writes the file (by hand, or a tool that knows about leases):
//! acpmux only reads it. With no file nothing more is held than before.
//!
//! The file: `{"reservations": [{"hosts": ["NAME", ...], "owner": "WHO", "until": "<RFC 3339>",
//! "id": "ID", "why": "TEXT"}, ...]}` (or the bare list). `hosts` matches a machine by name or
//! alias, any case (`placement::canonical`); an entry past its `until` holds nothing, and one
//! with no `until` holds until it is removed. `ACPMUX_RESERVATIONS_FILE` names another file;
//! `0` or `off` turns the read off.
//!
//! Reservations are facts about now: a question about another time (a fixed-clock test, `--at`)
//! is the registry's alone ([`for_now`]).

use serde_json::Value;
use std::path::{Path, PathBuf};

/// The environment variable that names the reservations file; `0` or `off`: none is read.
pub const ENV: &str = "ACPMUX_RESERVATIONS_FILE";
/// The file's name in acpmux's home (`config::home`).
pub const FILE: &str = "reservations.json";
/// How far a question's time may be from the clock and still be about now.
const NOW_SLACK_MS: u64 = 5 * 60 * 1000;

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

/// Every reservation in the file.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Ledger {
    entries: Vec<Entry>,
}

impl Ledger {
    /// The reservations in `doc` (`{"reservations": [...]}` or the bare list). `None`: not that
    /// shape, or an entry with no host, which never reads as "nothing is reserved".
    pub fn parse(doc: &Value) -> Option<Ledger> {
        let rows = doc.get("reservations").unwrap_or(doc).as_array()?;
        let mut entries = Vec::new();
        for row in rows {
            let row = row.as_object()?;
            let text = |v: Option<&Value>| {
                v.and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
            };
            let mut hosts: Vec<String> = row
                .get("hosts")?
                .as_array()?
                .iter()
                .filter_map(|h| text(Some(h)))
                .map(|h| crate::placement::canonical(&h))
                .collect();
            hosts.dedup();
            if hosts.is_empty() {
                return None;
            }
            entries.push(Entry {
                hosts,
                owner: text(row.get("owner")).unwrap_or_else(|| "someone".into()),
                until: text(row.get("until")),
                id: text(row.get("id")).unwrap_or_else(|| "a reservation".into()),
                why: text(row.get("why")).unwrap_or_default(),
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

/// The reservations file this process reads: `ACPMUX_RESERVATIONS_FILE`, else `reservations.json`
/// in acpmux's home. `None`: turned off.
pub fn path() -> Option<PathBuf> {
    match std::env::var_os(ENV) {
        Some(v) if v == "0" || v == "off" => None,
        Some(v) if !v.is_empty() => Some(PathBuf::from(v)),
        _ => Some(crate::config::home().join(FILE)),
    }
}

/// The reservations in the file at `path`. `None`: missing, unreadable or not its shape.
pub fn read(path: &Path) -> Option<Ledger> {
    Ledger::parse(&serde_json::from_slice(&std::fs::read(path).ok()?).ok()?)
}

/// The reservations now ([`path`], [`read`]): a small local file, read on each question.
pub fn load() -> Option<Ledger> {
    if let Some(l) = test_override() {
        return l;
    }
    if cfg!(test) {
        return None; // a test never reads this machine's real file; it sets one (`set_for_test`)
    }
    read(&path()?)
}

/// [`load`] for a question about `now_ms`: `None` unless that is about now.
pub fn for_now(now_ms: u64) -> Option<Ledger> {
    let clock = crate::store::now_ms();
    (clock.abs_diff(now_ms) <= NOW_SLACK_MS).then(load).flatten()
}

#[cfg(test)]
thread_local! {
    /// The reservations a test's thread reads instead (`set_for_test`): `Some(None)` reads none.
    static TEST_LEDGER: std::cell::RefCell<Option<Option<Ledger>>> =
        const { std::cell::RefCell::new(None) };
}

/// Make this test thread's placement read `ledger` as the reservations file.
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

/// What `new --machine HOST` on a reserved HOST fails with (`refuse_reserved`): who holds it,
/// until when, and the next host.
pub fn reserved_refusal(host: &str, why: &str, next: Option<&str>) -> String {
    let next = match next {
        Some(next) => format!("the next host is {next} (`acpmux new --machine {next}`)"),
        None => "no other host has room now (`acpmux machine pick` says why)".to_owned(),
    };
    format!(
        "not started: {host} is {why}, so new work is not started there; {next}. \
         Pass --reserved-ok only once the holder has said yes"
    )
}
