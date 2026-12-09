//! The hold a drain puts on a machine before it moves anything (`acpmux machine drain`,
//! `cli/run/host_drain.rs`): while it stands, this daemon's placement gives the machine no new
//! work (`placement.rs` `held`, `lane_hosts`), so the machine empties instead of filling again
//! behind the moves. `acpmux machine undrain` ends it.
//!
//! One file in acpmux's home, `host-drains.json`, written under a lock as
//! `placement/reach.rs`'s failures are. It holds for the placer that reads it: a drain run from
//! a hub holds the machine for every start that hub places; other placers stop when their own
//! registry holds the machine (`lanes.accept_new` false), and a chat that still lands there is
//! moved by the drain's next pass.
//!
//! A hold keeps the time it was first set: a drain that is run again resumes the same drain,
//! with the same bounds, instead of starting its clocks over.

use anyhow::Context as _;
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

/// The file in acpmux's home.
pub const FILE: &str = "host-drains.json";
/// The file's shape version.
pub const VERSION: u64 = 1;

/// One machine being emptied.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Hold {
    pub host: String,
    /// When the drain began (Unix ms): its wait bound counts from here.
    pub since_ms: u64,
    /// Where its chats go: `auto` or a machine.
    #[serde(default)]
    pub to: String,
    /// When it must be empty, for a drain with a deadline.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub deadline_ms: Option<u64>,
}

#[derive(Default, Serialize, Deserialize)]
struct Saved {
    #[serde(default)]
    version: u64,
    #[serde(default)]
    holds: Vec<Hold>,
}

pub fn path() -> PathBuf {
    crate::config::home().join(FILE)
}

fn parse(bytes: &[u8]) -> Vec<Hold> {
    match serde_json::from_slice::<Saved>(bytes) {
        // A later shape may mean something this build cannot read: it holds nothing here.
        Ok(s) if s.version <= VERSION => s.holds,
        _ => Vec::new(),
    }
}

/// The holds in `path`; none when it is missing or cannot be read.
pub fn read(path: &Path) -> Vec<Hold> {
    std::fs::read(path).map(|b| parse(&b)).unwrap_or_default()
}

fn same(a: &str, b: &str) -> bool {
    crate::placement::canonical(a) == crate::placement::canonical(b)
}

/// The hold on any of `names` (a machine's name and aliases).
pub fn of<'a>(holds: &'a [Hold], names: &[String]) -> Option<&'a Hold> {
    holds.iter().find(|h| names.iter().any(|n| same(n, &h.host)))
}

/// Why placement gives a held machine no work.
pub fn why(hold: &Hold) -> String {
    format!("draining: being emptied (acpmux machine undrain {} ends it)", hold.host)
}

fn update<T>(path: &Path, edit: impl FnOnce(&mut Vec<Hold>) -> T) -> anyhow::Result<T> {
    if let Some(dir) = path.parent() {
        crate::config::private_state_dir(dir)?;
    }
    let lock = crate::config::private_state_rw(&path.with_extension("lock"))?;
    let _held = cmux_file_lock::FileLock::take(lock, cmux_file_lock::Kind::Exclusive)
        .with_context(|| format!("lock {}", path.display()))?;
    let mut holds = match std::fs::read(path) {
        Ok(bytes) => parse(&bytes),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Vec::new(),
        Err(e) => return Err(e).with_context(|| format!("read {}", path.display())),
    };
    let result = edit(&mut holds);
    let saved = Saved { version: VERSION, holds };
    crate::config::write_atomic(path, &serde_json::to_vec_pretty(&saved)?)?;
    Ok(result)
}

/// Holds `want.host`, and answers the hold that stands: the one already there (its start and
/// deadline kept, its destination taken from `want`), else `want`.
pub fn set(path: &Path, want: Hold) -> anyhow::Result<Hold> {
    update(path, |holds| {
        if let Some(h) = holds.iter_mut().find(|h| same(&h.host, &want.host)) {
            h.to = want.to.clone();
            if h.deadline_ms.is_none() {
                h.deadline_ms = want.deadline_ms;
            }
            return h.clone();
        }
        holds.push(want.clone());
        want
    })
}

/// Ends the hold on `host`: the hold it was, if any.
pub fn clear(path: &Path, host: &str) -> anyhow::Result<Option<Hold>> {
    update(path, |holds| {
        let at = holds.iter().position(|h| same(&h.host, host))?;
        Some(holds.remove(at))
    })
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "host_drain_hold_tests.rs"]
mod tests;
