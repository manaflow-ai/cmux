//! A session's answering session: the `session.reply_to` tag. Leo: "chiefs need to be
//! aliased/aliasable and messageable and visible to all other agent sessions".
//!
//! A program that runs each piece of work in a short-lived session it deletes afterwards (one
//! session per turn, say) tags each one `session.reply_to=<its own stable session>`. Anything
//! stamped with the short-lived name (the `Sent-by:` trailer, `createdBy.session`, a lane's
//! report-to parent) would be an address nobody can answer an hour later (`no session named
//! ...`). So the daemon:
//!
//! - stamps the answering session, never the tagged one, while the answering session is live
//!   (`sent_by::of_session`, `hub/created_by.rs`, `server/lane_parent.rs`);
//! - resolves a tagged session that runs no turn (idle, closed, disconnected) to its answering
//!   session, and a name no session has any more through [`Table`], which keeps each tagged
//!   name after its session is gone, newest last, at most [`KEPT`];
//! - reads a seed file next to the table (`reply-to.seed.json`, `{"NAME": "TARGET"}`, a `NAME`
//!   ending in `*` a prefix), which a program writes for names it gave out before it tagged them;
//! - prefers a live session of this machine whose whole name or `session.alias` is a bare key
//!   over peers' sessions of the same name (`hub/locate.rs`).
//!
//! acpmux knows nothing about who sets the tag: any session may name any session here.

use serde_json::Value;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime};

/// The tag naming the session that answers for this one.
pub const TAG: &str = "session.reply_to";
/// Most names [`Table`] keeps; the oldest goes first.
pub const KEPT: usize = 4096;
/// A changed table is written at most this often (a busy program tags a session a turn).
const SAVE_EVERY: Duration = Duration::from_secs(10);
const FILE: &str = "reply-to.json";
const SEED: &str = "reply-to.seed.json";

/// Whether a session in `status` runs no turn, so nobody reads what is sent to it.
pub fn is_resting(status: &str) -> bool {
    matches!(status, "idle" | "closed" | "disconnected")
}

/// The answering session a session list row names, if any.
pub fn of_row(row: &Value) -> Option<&str> {
    let v = row.get("tags")?.get(TAG)?;
    let v = v.as_str().or_else(|| v.get("value")?.as_str())?.trim();
    (!v.is_empty()).then_some(v)
}

/// The names of sessions that named an answering session, kept after the sessions are gone.
#[derive(Default)]
pub struct Table {
    dir: Option<PathBuf>,
    loaded: bool,
    names: Vec<(String, String)>,
    seed: Vec<(String, String)>,
    seed_stamp: Option<SystemTime>,
    dirty: bool,
    saved_at: Option<Instant>,
}

impl Table {
    /// A table kept in `dir` (None: in memory only, as a test's hub).
    pub fn at(dir: Option<PathBuf>) -> Self {
        Self { dir, ..Self::default() }
    }

    fn load(&mut self) {
        if self.loaded {
            return;
        }
        self.loaded = true;
        let Some(dir) = &self.dir else { return };
        if let Ok(bytes) = std::fs::read(dir.join(FILE))
            && let Ok(names) = serde_json::from_slice::<Vec<(String, String)>>(&bytes)
        {
            self.names = names;
            let over = self.names.len().saturating_sub(KEPT);
            self.names.drain(..over);
        }
    }

    fn read_seed(&mut self) {
        let Some(dir) = &self.dir else { return };
        let path = dir.join(SEED);
        let stamp = std::fs::metadata(&path).and_then(|m| m.modified()).ok();
        if stamp == self.seed_stamp {
            return;
        }
        self.seed_stamp = stamp;
        self.seed = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice::<serde_json::Map<String, Value>>(&b).ok())
            .map(|m| {
                m.into_iter()
                    .filter_map(|(k, v)| Some((k, v.as_str()?.trim().to_owned())))
                    .filter(|(k, v)| !k.trim().is_empty() && !v.is_empty())
                    .collect()
            })
            .unwrap_or_default();
    }

    /// Keeps that session `name` answers through `target`. Answers whether that is new.
    pub fn note(&mut self, name: &str, target: &str) -> bool {
        self.load();
        let (name, target) = (name.trim(), target.trim());
        if name.is_empty() || target.is_empty() || name == target {
            return false;
        }
        if self.names.last().is_some_and(|(n, t)| n == name && t == target) {
            return false;
        }
        self.names.retain(|(n, _)| n != name);
        self.names.push((name.to_owned(), target.to_owned()));
        let over = self.names.len().saturating_sub(KEPT);
        self.names.drain(..over);
        self.dirty = true;
        self.save_due();
        true
    }

    /// The session that answers for `name`: a kept name first, then the seed's whole name, then
    /// its longest prefix (`NAME*`).
    pub fn lookup(&mut self, name: &str) -> Option<String> {
        self.load();
        self.save_due();
        let name = name.trim();
        if let Some((_, t)) = self.names.iter().rev().find(|(n, _)| n == name) {
            return Some(t.clone());
        }
        self.read_seed();
        if let Some((_, t)) = self.seed.iter().find(|(n, _)| n == name) {
            return Some(t.clone());
        }
        self.seed
            .iter()
            .filter_map(|(n, t)| Some((n.strip_suffix('*')?, t)))
            .filter(|(p, _)| !p.is_empty() && name.starts_with(p) && name.len() > p.len())
            .max_by_key(|(p, _)| p.len())
            .map(|(_, t)| t.clone())
    }

    fn save_due(&mut self) {
        if !self.dirty || self.saved_at.is_some_and(|at| at.elapsed() < SAVE_EVERY) {
            return;
        }
        self.save();
    }

    /// Writes a changed table now.
    pub fn save(&mut self) {
        if !self.dirty {
            return;
        }
        self.dirty = false;
        self.saved_at = Some(Instant::now());
        let Some(dir) = &self.dir else { return };
        if let Err(e) = write(dir, &self.names) {
            tracing::warn!("reply-to table not saved: {e}");
        }
    }
}

fn write(dir: &Path, names: &[(String, String)]) -> std::io::Result<()> {
    std::fs::create_dir_all(dir)?;
    let tmp = dir.join(format!("{FILE}.tmp"));
    std::fs::write(&tmp, serde_json::to_vec(names)?)?;
    std::fs::rename(tmp, dir.join(FILE))
}

#[cfg(all(test, acpmux_tests_rest))]
#[path = "reply_to_tests.rs"]
mod tests;
