//! The runs here that the phone another of the owner's daemons serves as its Mac app sent
//! through that daemon (`_meta.acpmux.appPhone`, `server/remote_guard/owner_phone_app.rs`). Each
//! ends when that daemon says the phone's Full access went off or the phone was removed
//! (`_acpmux/owner_phone_changed` naming the same `appPhone`), whether or not the daemon still
//! waits on the run: the phone hung up, or that daemon restarted, since it forwarded it. A new
//! credential the Mac app issues the phone (each launch, each reconnect) ends none. In memory
//! only: a run this daemon restores after its own restart carries no claim.
//!
//! A claim names the phone by an opaque key (`Pairing::app_phone_key`): the SHA-256 of the
//! forwarding daemon's own pairing origin and the phone's record name there. This daemon learns
//! no name, and two daemons that pair one phone never end each other's runs. A claim only ever
//! ends a run, and is read only from a link that presented this daemon's peer token, which
//! controls every chat here already (`server/prompt_cancel.rs`): it gives nothing.

use std::collections::HashMap;
use std::sync::{Arc, Mutex as StdMutex, PoisonError, Weak};

/// What ends one claimed run (`server/prompt_cancel.rs` `PromptStop`): the run holds it, and its
/// claim goes with it.
pub type Stop = Arc<dyn Fn() + Send + Sync>;

/// How many ends [`AppClaims::end`] keeps before it drops those over [`ENDED_KEPT_MS`] older than
/// the newest.
const MAX_ENDED: usize = 4096;
const ENDED_KEPT_MS: u64 = 60 * 60 * 1000;

#[derive(Default)]
pub struct AppClaims {
    /// Each live claim: its key, the forwarding daemon's clock when it claimed it, its stop.
    runs: StdMutex<Vec<(String, u64, Weak<dyn Fn() + Send + Sync>)>>,
    /// Each key's newest end, by the forwarding daemon's clock: a claim read no later than it,
    /// arriving after it (requests run concurrently), ends at once.
    ended: StdMutex<HashMap<String, u64>>,
}

impl AppClaims {
    /// A run claimed for `key` at `at` (the forwarding daemon's clock), which `stop` ends. Kept
    /// first, then read against the key's ends, as [`Self::end`] notes the end first, then reads
    /// the claims: whichever comes second sees the other, so no end passes a claim by.
    pub fn claim(&self, key: &str, at: u64, stop: &Stop) {
        {
            let mut runs = self.runs.lock().unwrap_or_else(PoisonError::into_inner);
            runs.retain(|(.., run)| run.strong_count() > 0);
            runs.push((key.to_owned(), at, Arc::downgrade(stop)));
        }
        let ended = self.ended.lock().unwrap_or_else(PoisonError::into_inner).get(key).copied();
        if ended.is_some_and(|end| at <= end) {
            stop();
        }
    }

    /// The forwarding daemon says `key`'s phone had its Full access turned off or was removed at
    /// `epoch` (its clock): every run claimed for it at or before then ends. How many it ended.
    pub fn end(&self, key: &str, epoch: u64) -> usize {
        // Another daemon's clock: at most a day ahead of this one's, so no notice ends the key's
        // later claims for good.
        let epoch = epoch.min(crate::store::now_ms().saturating_add(24 * 60 * 60 * 1000));
        {
            let mut ended = self.ended.lock().unwrap_or_else(PoisonError::into_inner);
            let at = ended.entry(key.to_owned()).or_insert(epoch);
            *at = (*at).max(epoch);
            // Bounded: a claim an hour older than the newest end never arrives.
            if ended.len() > MAX_ENDED {
                let newest = ended.values().copied().max().unwrap_or(0);
                ended.retain(|_, at| at.saturating_add(ENDED_KEPT_MS) >= newest);
            }
        }
        let stops: Vec<Stop> = {
            let mut runs = self.runs.lock().unwrap_or_else(PoisonError::into_inner);
            runs.retain(|(.., run)| run.strong_count() > 0);
            let ends = |(k, at, _): &&(String, u64, Weak<dyn Fn() + Send + Sync>)| {
                k == key && *at <= epoch
            };
            runs.iter().filter(ends).filter_map(|(.., run)| run.upgrade()).collect()
        };
        // Outside the lock: a stop takes the chat's own.
        for stop in &stops {
            stop();
        }
        stops.len()
    }

    /// The live claims, as `(key, at)` (tests).
    #[doc(hidden)]
    pub fn for_tests(&self) -> Vec<(String, u64)> {
        let mut runs = self.runs.lock().unwrap_or_else(PoisonError::into_inner);
        runs.retain(|(.., run)| run.strong_count() > 0);
        runs.iter().map(|(k, at, _)| (k.clone(), *at)).collect()
    }
}
