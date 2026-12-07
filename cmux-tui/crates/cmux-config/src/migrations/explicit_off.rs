//! A person's "off" for the two phone settings T45 turned on by default,
//! given back once.
//!
//! Until T45, `mobile.siteDataHandoff` and `mobile.startFromPhone` were off
//! by default, and a settings write equal to the default removes its key
//! (`settings.set`; Swift `isUnsetValue`). So turning either one off left no
//! key behind, and once the default became on, that person read as on. The
//! settings history ([`crate::history`]) still holds the file's texts: when
//! the key's last value in it was `true` and the file has no key now, the
//! person turned it off, and [`plan`] writes `false` for them.
//!
//! The history is read by its texts, not its `keys`: a change made while no
//! owner ran is recorded with no keys. It covers the file's whole life only
//! when its oldest entry starts from no file (an empty `before`); a file
//! older than the history, or a history cut to its newest entries, may have
//! lost the change. Then an install that ran before T45 ([`ran_before_t45`])
//! keeps site data handoff off (it was off for everyone who had not turned it
//! on); a new install keeps T45's defaults.

use serde_json::Value;

use crate::history::HistoryEntry;
use crate::jsonc;
use crate::store::{Edit, EditKind, Target};
use crate::value::value_at;

/// The ledger id ([`super::once::Ledger`]) that keeps this to one run.
pub const ID: &str = "t45:restore-explicit-off";

/// When T45's new defaults reached the source the app is built from (unix
/// milliseconds, 2026-12-06T17:48:16Z). Anything an owner recorded before it
/// came from a build with the old defaults.
pub const T45_AT_MS: u64 = 1_796_579_296_000;

const SITE_DATA_HANDOFF: &str = "mobile.siteDataHandoff";
const START_FROM_PHONE: &str = "mobile.startFromPhone";

/// What the history says about one key that the file does not have.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Finding {
    /// Its last value was `true`: the person turned it off.
    TurnedOff,
    /// Its last value was something else (`false` taken out turns it on now).
    Other,
    /// No text the history holds has it.
    NotInHistory,
}

/// The key's value in `text`, the way the owner reads the file: nested
/// members only (a literal dotted member is not the setting).
fn value_in(text: &str, path: &[&str]) -> Result<Option<Value>, ()> {
    if text.trim().is_empty() {
        return Ok(None);
    }
    let root = jsonc::parse(text).map_err(|_| ())?;
    Ok(value_at(&root, path).cloned())
}

/// The key's last value in `history` (oldest first), read from the newest
/// text back. A text that does not parse ends the search: what came before
/// it is not this file's story.
pub fn finding(path: &[&str], history: &[HistoryEntry]) -> Finding {
    for entry in history.iter().rev() {
        match value_in(&entry.before, path) {
            Ok(Some(Value::Bool(true))) => return Finding::TurnedOff,
            Ok(Some(_)) => return Finding::Other,
            Ok(None) => {}
            Err(()) => return Finding::NotInHistory,
        }
    }
    Finding::NotInHistory
}

/// Whether `history` (oldest first) reaches back to before the file existed:
/// every change of every key is then in it.
pub fn covers_whole_life(history: &[HistoryEntry]) -> bool {
    history.first().is_some_and(|entry| entry.before.trim().is_empty())
}

/// Whether an owner on this Mac recorded anything before T45: a settings
/// change in the history or a migration in the ledger (unix seconds).
pub fn ran_before_t45(
    history: &[HistoryEntry],
    ledger_at_secs: impl IntoIterator<Item = u64>,
) -> bool {
    history.iter().any(|entry| entry.at < T45_AT_MS)
        || ledger_at_secs.into_iter().any(|at| at.saturating_mul(1000) < T45_AT_MS)
}

/// The edits that give the person's "off" back: an exact `false` (kept even
/// if a later default is off) for each key the file lacks whose history says
/// it was turned off; and, where the history cannot say and this install ran
/// before T45, for site data handoff alone.
pub fn plan(file: &Value, history: &[HistoryEntry], before_t45: bool) -> Vec<Edit> {
    let whole_life = covers_whole_life(history);
    [SITE_DATA_HANDOFF, START_FROM_PHONE]
        .into_iter()
        .filter_map(|key| {
            let path: Vec<&str> = key.split('.').collect();
            if value_at(file, &path).is_some() {
                return None;
            }
            let restore = match finding(&path, history) {
                Finding::TurnedOff => true,
                Finding::Other => false,
                Finding::NotInHistory => !whole_life && before_t45 && key == SITE_DATA_HANDOFF,
            };
            restore.then(|| Edit {
                target: Target::Path(path.iter().map(|part| (*part).to_string()).collect()),
                kind: EditKind::SetExact(Value::Bool(false)),
            })
        })
        .collect()
}
